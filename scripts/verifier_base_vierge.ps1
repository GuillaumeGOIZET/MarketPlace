# ===========================================================================
# TP Marketplace - verifier_base_vierge.ps1
#
# Rejoue tout le projet sur un serveur PostgreSQL neuf, sans toucher à la
# base de développement :
#   1. démarre un conteneur jetable postgres:16.4 (sans port exposé ni volume,
#      mots de passe tirés au hasard) ;
#   2. 01_create.sql, mot de passe de l'API (+ connexion de api_gpa), 02_data.sql,
#      puis contrôle des volumes (10 000 à 100 000 lignes par table) ;
#   3. les 5 scripts de test (nombre de OK / KO) ;
#   4. 03_requetes.sql ;
#   5. si exports/04_donnees_insert.sql existe (scripts/preparer_rendu.ps1) :
#      base neuve, 01_create.sql, import de l'export, comparaison du nombre
#      de lignes de chaque table avec l'en-tête de l'export ;
#   6. supprime le conteneur (sauf avec -GarderConteneur).
#
# Lancement, depuis le dossier du projet (Docker Desktop démarré) :
#   powershell -ExecutionPolicy Bypass -File scripts/verifier_base_vierge.ps1
# Durée : environ 2 minutes.
# ===========================================================================
param(
    [switch]$GarderConteneur
)

$racine = Split-Path -Parent $PSScriptRoot
Set-Location $racine
$nom = 'marketplace-verif'
$utilisateur = 'marketplace_admin'
$base = 'marketplace'
$script:nbKo = 0
$chrono = [System.Diagnostics.Stopwatch]::StartNew()

function Write-Etape([string]$texte) {
    Write-Host ''
    Write-Host "=== $texte" -ForegroundColor Cyan
}
function Write-Resultat([bool]$ok, [string]$texte) {
    if ($ok) { Write-Host "OK  $texte" -ForegroundColor Green }
    else     { Write-Host "KO  $texte" -ForegroundColor Red; $script:nbKo++ }
}

# Exécute un script SQL dans le conteneur. La sortie va dans /tmp/sortie.txt
# (dans le conteneur) pour ne pas rapatrier des dizaines de Mo.
function Invoke-Script([string]$fichier, [string]$baseCible = $base, [switch]$ArretSurErreur) {
    $option = ''
    if ($ArretSurErreur) { $option = '-v ON_ERROR_STOP=1' }
    $debut = Get-Date
    docker exec $nom sh -c "psql -U $utilisateur -d $baseCible $option -f $fichier > /tmp/sortie.txt 2>&1"
    return @{ Code = $LASTEXITCODE; Secondes = [int]((Get-Date) - $debut).TotalSeconds }
}
# Nombre de lignes de /tmp/sortie.txt qui contiennent un motif
function Get-NbLignes([string]$motif) {
    return [int](docker exec $nom sh -c "grep -c '$motif' /tmp/sortie.txt")
}
function Show-FinSortie {
    docker exec $nom sh -c 'tail -n 15 /tmp/sortie.txt' | ForEach-Object { Write-Host "    $_" }
}
# Nombre de lignes de chaque table d'une base : table -> nombre
function Get-Comptage([string]$baseCible) {
    $sql = @'
SELECT table_schema || '.' || table_name,
       (xpath('/row/n/text()',
              query_to_xml(format('SELECT count(*) AS n FROM %I.%I', table_schema, table_name),
                           false, true, '')))[1]::text
FROM information_schema.tables
WHERE table_type = 'BASE TABLE'
  AND table_schema IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie');
'@
    $resultat = @{}
    $sql | docker exec -i $nom psql -U $utilisateur -d $baseCible -At -F ';' | ForEach-Object {
        $p = $_ -split ';'
        if ($p.Count -eq 2) { $resultat[$p[0]] = [int]$p[1] }
    }
    return $resultat
}
function Remove-Conteneur {
    docker rm -f $nom 2>&1 | Out-Null
}

try {
    # -----------------------------------------------------------------------
    Write-Etape 'Démarrage d''un serveur PostgreSQL neuf'
    Remove-Conteneur
    $mdp = [guid]::NewGuid().ToString('N')
    $mdpApi = [guid]::NewGuid().ToString('N')
    docker run -d --name $nom `
        -e POSTGRES_USER=$utilisateur -e POSTGRES_PASSWORD=$mdp -e POSTGRES_DB=$base `
        -e API_GPA_PASSWORD=$mdpApi -e TZ=Europe/Paris -e PGTZ=Europe/Paris `
        --mount "type=bind,source=$racine\sql,target=/sql,readonly" `
        postgres:16.4 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'docker run a échoué (Docker Desktop est-il démarré ?)' }

    # Prêt quand il accepte les connexions TCP : pendant son initialisation,
    # le serveur provisoire n'écoute que sur un socket local.
    $pret = $false
    for ($i = 0; $i -lt 90 -and -not $pret; $i++) {
        Start-Sleep -Seconds 1
        docker exec $nom pg_isready -h 127.0.0.1 -U $utilisateur -d $base 2>&1 | Out-Null
        $pret = ($LASTEXITCODE -eq 0)
    }
    Write-Resultat $pret 'serveur prêt'
    if (-not $pret) { throw 'le serveur ne répond pas' }

    # -----------------------------------------------------------------------
    Write-Etape 'Création et chargement'
    $r = Invoke-Script '/sql/01_create.sql' -ArretSurErreur
    Write-Resultat ($r.Code -eq 0) "01_create.sql ($($r.Secondes) s)"
    if ($r.Code -ne 0) { Show-FinSortie; throw 'création impossible' }

    docker exec $nom sh /sql/definir_mot_de_passe_api.sh | Out-Null
    Write-Resultat ($LASTEXITCODE -eq 0) 'mot de passe de api_gpa défini'
    # Connexion réseau avec mot de passe, comme le ferait la GPA API
    $qui = docker exec -e PGPASSWORD=$mdpApi $nom psql -h 127.0.0.1 -U api_gpa -d $base -At -c 'SELECT current_user'
    Write-Resultat ($qui -eq 'api_gpa') 'connexion de api_gpa avec son mot de passe'

    $r = Invoke-Script '/sql/02_data.sql' -ArretSurErreur
    Write-Resultat ($r.Code -eq 0) "02_data.sql ($($r.Secondes) s)"
    if ($r.Code -ne 0) { Show-FinSortie; throw 'chargement impossible' }

    # Contrôles de cohérence de fin de 02_data.sql : dernière colonne du
    # tableau qui suit l'en-tête « anomalies », toutes doivent valoir 0
    $anomalies = docker exec $nom sh -c 'awk ''/anomalies/{f=1;next} f && /\|/ {print $NF}'' /tmp/sortie.txt'
    $nonNulles = @($anomalies | Where-Object { $_ -ne '0' })
    Write-Resultat ($anomalies.Count -ge 11 -and $nonNulles.Count -eq 0) "$($anomalies.Count) contrôles de cohérence à 0 anomalie"

    $comptage = Get-Comptage $base
    $referentiels = 'comptes.role', 'ventes.mode_paiement', 'catalogue.categorie'
    $horsBornes = @($comptage.Keys | Where-Object {
        $_ -notin $referentiels -and ($comptage[$_] -lt 10000 -or $comptage[$_] -gt 100000) })
    $total = ($comptage.Values | Measure-Object -Sum).Sum
    Write-Resultat ($comptage.Count -eq 25 -and $horsBornes.Count -eq 0) `
        ("{0} tables, {1:N0} lignes ; hors référentiels, toutes entre 10 000 et 100 000" -f $comptage.Count, $total)
    $horsBornes | ForEach-Object { Write-Host "    $_ : $($comptage[$_])" }

    # -----------------------------------------------------------------------
    Write-Etape 'Tests'
    Get-ChildItem (Join-Path $racine 'sql/tests') -Filter 'test_*.sql' | Sort-Object Name | ForEach-Object {
        $r = Invoke-Script "/sql/tests/$($_.Name)"
        $ok = Get-NbLignes 'OK '
        $ko = Get-NbLignes 'KO '
        $err = Get-NbLignes 'ERROR'
        if ($_.Name -like 'test_04*') {
            # test_04 mesure des temps : on vérifie seulement qu'il va au bout
            $lignes = Get-NbLignes 'ix_'
            Write-Resultat ($r.Code -eq 0 -and $err -eq 0 -and $lignes -ge 10) "$($_.Name) : mesures faites ($($r.Secondes) s)"
        } else {
            Write-Resultat ($r.Code -eq 0 -and $err -eq 0 -and $ko -eq 0 -and $ok -gt 0) "$($_.Name) : $ok OK, $ko KO ($($r.Secondes) s)"
        }
    }

    # -----------------------------------------------------------------------
    Write-Etape 'Requêtes du sujet'
    $r = Invoke-Script '/sql/03_requetes.sql' -ArretSurErreur
    $nbResultats = Get-NbLignes 'rows)'
    Write-Resultat ($r.Code -eq 0) "03_requetes.sql : $nbResultats résultats affichés ($($r.Secondes) s)"
    if ($r.Code -ne 0) { Show-FinSortie }

    # -----------------------------------------------------------------------
    Write-Etape 'Import de l''export INSERT INTO'
    $export = Join-Path $racine 'exports\04_donnees_insert.sql'
    if (-not (Test-Path $export)) {
        Write-Host 'exports/04_donnees_insert.sql absent : lancer d''abord scripts/preparer_rendu.ps1' -ForegroundColor Yellow
    } else {
        docker cp $export "${nom}:/tmp/04_donnees_insert.sql" | Out-Null
        docker exec $nom createdb -U $utilisateur marketplace_import
        $r = Invoke-Script '/sql/01_create.sql' 'marketplace_import' -ArretSurErreur
        Write-Resultat ($r.Code -eq 0) "01_create.sql sur une base neuve ($($r.Secondes) s)"
        $r = Invoke-Script '/tmp/04_donnees_insert.sql' 'marketplace_import' -ArretSurErreur
        Write-Resultat ($r.Code -eq 0) "import de 04_donnees_insert.sql ($($r.Secondes) s)"
        if ($r.Code -ne 0) { Show-FinSortie }

        # Comptages attendus : lignes « --   schema.table   nombre » de l'en-tête
        $attendu = @{}
        Get-Content $export -TotalCount 80 -Encoding UTF8 | ForEach-Object {
            if ($_ -match '^--\s+(\w+\.\w+)\s+(\d+)\s*$') { $attendu[$matches[1]] = [int]$matches[2] }
        }
        $importe = Get-Comptage 'marketplace_import'
        $ecarts = @($attendu.Keys | Where-Object { $importe[$_] -ne $attendu[$_] })
        Write-Resultat ($attendu.Count -eq 25 -and $ecarts.Count -eq 0) `
            "$($attendu.Count) tables importées avec le nombre de lignes attendu"
        $ecarts | ForEach-Object { Write-Host "    $_ : $($importe[$_]) au lieu de $($attendu[$_])" }

        # Les séquences IDENTITY ont été recalées : une nouvelle ligne ne
        # doit pas réutiliser un id existant
        $sqlInsert = "BEGIN; INSERT INTO messagerie.message (id_expediteur, id_destinataire, sujet, contenu) VALUES (1, 2, 'test', 'test'); ROLLBACK;"
        $sqlInsert | docker exec -i $nom psql -U $utilisateur -d marketplace_import -v ON_ERROR_STOP=1 -q 2>&1 | Out-Null
        Write-Resultat ($LASTEXITCODE -eq 0) 'ajout d''une ligne après import (séquences recalées)'
    }
}
catch {
    Write-Resultat $false "arrêt : $_"
}
finally {
    if ($GarderConteneur) {
        Write-Host ''
        Write-Host "Conteneur conservé : docker exec -it $nom psql -U $utilisateur -d $base" -ForegroundColor Yellow
    } else {
        Remove-Conteneur
    }
}

Write-Host ''
if ($script:nbKo -eq 0) {
    Write-Host ("Tout est OK ({0:mm\:ss})" -f $chrono.Elapsed) -ForegroundColor Green
    exit 0
} else {
    Write-Host ("{0} point(s) KO ({1:mm\:ss})" -f $script:nbKo, $chrono.Elapsed) -ForegroundColor Red
    exit 1
}
