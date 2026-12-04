# ===========================================================================
# TP Marketplace - preparer_rendu.ps1
#
# Prépare le zip à rendre :
#   1. compte les lignes de chaque table de la base de développement ;
#   2. exporte ses données en INSERT INTO (pg_dump) dans
#      exports/04_donnees_insert.sql, avec les comptages en en-tête ;
#   3. rassemble les fichiers du rendu dans exports/rendu/ (MCD, SQL,
#      export, tests, README ; pas les scripts PowerShell) ;
#   4. compresse ce dossier dans exports/<NomZip>.
#
# Prérequis : la base de développement tourne (docker compose up -d) et a été
# remplie par 01_create.sql puis 02_data.sql.
#
# Lancement, depuis le dossier du projet :
#   powershell -ExecutionPolicy Bypass -File scripts/preparer_rendu.ps1
# Puis vérifier le rendu sur un serveur neuf :
#   powershell -ExecutionPolicy Bypass -File scripts/verifier_base_vierge.ps1
# ===========================================================================
param(
    [string]$NomZip = 'TP_BDD_Marketplace.zip'
)

$racine = Split-Path -Parent $PSScriptRoot
Set-Location $racine
$exports = Join-Path $racine 'exports'
New-Item -ItemType Directory -Force $exports | Out-Null
$utf8SansBom = New-Object System.Text.UTF8Encoding $false
$schemas = 'comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie'

# Lit une valeur du fichier .env (valeur par défaut si absente)
function Read-ValeurEnv([string]$nom, [string]$defaut) {
    $ligne = Get-Content (Join-Path $racine '.env') -ErrorAction SilentlyContinue |
             Where-Object { $_ -match "^\s*$nom\s*=" } | Select-Object -First 1
    if ($ligne) { return ($ligne -split '=', 2)[1].Trim() }
    return $defaut
}
$utilisateur = Read-ValeurEnv 'POSTGRES_USER' 'marketplace_admin'
$base        = Read-ValeurEnv 'POSTGRES_DB' 'marketplace'

function Stop-Erreur([string]$message) {
    Write-Host "ERREUR : $message" -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------------------
# 1. Nombre de lignes par table (écrit en tête de l'export, et relu par
#    verifier_base_vierge.ps1 pour contrôler l'import)
# query_to_xml exécute un count(*) différent pour chaque table dans une
# seule requête.
# ---------------------------------------------------------------------------
Write-Host '=== Comptage des lignes de la base de développement' -ForegroundColor Cyan
$sqlComptage = @'
SELECT format('--   %-32s %8s', table_schema || '.' || table_name,
              (xpath('/row/n/text()',
                     query_to_xml(format('SELECT count(*) AS n FROM %I.%I', table_schema, table_name),
                                  false, true, '')))[1]::text)
FROM information_schema.tables
WHERE table_type = 'BASE TABLE'
  AND table_schema IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie')
ORDER BY table_schema, table_name;
'@
$comptages = $sqlComptage | docker compose exec -T db psql -U $utilisateur -d $base -At
if ($LASTEXITCODE -ne 0 -or $comptages.Count -lt 25) {
    Stop-Erreur 'impossible de compter les lignes : la base de développement est-elle démarrée et remplie ?'
}
$comptages | ForEach-Object { Write-Host $_ }

# ---------------------------------------------------------------------------
# 2. Export des données en INSERT INTO
#   --data-only          : les données seulement (la structure est dans 01_create.sql)
#   --column-inserts     : INSERT INTO table (colonnes...) VALUES (...)
#   --rows-per-insert    : 1 000 lignes par INSERT, bien plus rapide à rejouer
#   --disable-triggers   : triggers désactivés pendant l'import (données déjà
#                          cohérentes, les triggers métier ne doivent pas les recalculer)
# Les colonnes générées (prix_ttc, montant_ttc...) ne sont pas exportées :
# PostgreSQL les recalcule à l'import.
# pg_dump avertit d'une clé étrangère circulaire sur categorie (la catégorie
# mère est dans la même table) : c'est normal, --disable-triggers règle le
# problème à l'import.
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Export des données (pg_dump)' -ForegroundColor Cyan
$argsDump = @('compose', 'exec', '-T', 'db', 'pg_dump', '-U', $utilisateur, '-d', $base,
              '--data-only', '--column-inserts', '--rows-per-insert=1000', '--disable-triggers',
              '--no-owner', '--no-privileges', '-f', '/tmp/donnees_brutes.sql')
$schemas | ForEach-Object { $argsDump += @('-n', $_) }
docker @argsDump
if ($LASTEXITCODE -ne 0) { Stop-Erreur 'pg_dump a échoué' }

$brut = Join-Path $exports 'donnees_brutes.sql'
docker compose cp db:/tmp/donnees_brutes.sql $brut
if ($LASTEXITCODE -ne 0) { Stop-Erreur 'copie de l''export hors du conteneur impossible' }
docker compose exec -T db rm -f /tmp/donnees_brutes.sql

$entete = @"
-- ===========================================================================
-- TP Marketplace - 04_donnees_insert.sql
-- Export des données de test en INSERT INTO (pg_dump), généré le $(Get-Date -Format 'dd/MM/yyyy à HH:mm').
--
-- C'est le jeu de données de référence du rendu. 02_data.sql, qui l'a
-- produit, tire des valeurs au hasard et date tout par rapport au jour du
-- chargement : ce fichier fige un tirage.
--
-- À rejouer sur une base vide, après 01_create.sql :
--   psql -U marketplace_admin -d marketplace -v ON_ERROR_STOP=1 -f /sql/04_donnees_insert.sql
--
-- - Les INSERT regroupent 1 000 lignes chacun et nomment leurs colonnes.
-- - Les triggers sont désactivés pendant l'import (ALTER TABLE ... DISABLE
--   TRIGGER ALL, réservé à un superutilisateur) : les données sont déjà
--   cohérentes, les triggers métier ne doivent pas les recalculer.
-- - Les colonnes générées (prix TTC, montants TTC) ne figurent pas dans les
--   INSERT : PostgreSQL les recalcule.
-- - Les séquences des colonnes IDENTITY sont recalées à la fin (setval).
-- - Les dates sont celles du jour de l'export : rejoué plus tard, « la
--   semaine prochaine » de la requête 2 peut être vide. Pour une démonstration
--   à jour, recharger plutôt 02_data.sql.
--
-- Nombre de lignes par table :
$($comptages -join "`n")
-- ===========================================================================


"@

# En-tête + export brut, sans charger les ~150 Mo en mémoire
$final = Join-Path $exports '04_donnees_insert.sql'
$sortie = [System.IO.File]::Create($final)
try {
    $octets = $utf8SansBom.GetBytes($entete.Replace("`r`n", "`n"))
    $sortie.Write($octets, 0, $octets.Length)
    $entree = [System.IO.File]::OpenRead($brut)
    try { $entree.CopyTo($sortie) } finally { $entree.Close() }
} finally { $sortie.Close() }
Remove-Item $brut
Write-Host ("Export : {0} ({1:N0} Mo)" -f $final, ((Get-Item $final).Length / 1MB))

# ---------------------------------------------------------------------------
# 3. Dossier du rendu (même arborescence que le dépôt, plus l'export)
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Rassemblement des fichiers' -ForegroundColor Cyan
$rendu = Join-Path $exports 'rendu'
if (Test-Path $rendu) { Remove-Item -Recurse -Force $rendu }

$fichiers = @(
    'README.md', 'docker-compose.yml', '.env.example',
    'MCD_MarketPlace_v2.loo', 'docs/MCD_MarketPlace.png',
    'sql/01_create.sql', 'sql/02_data.sql', 'sql/03_requetes.sql',
    'sql/definir_mot_de_passe_api.sh'
)
# Les scripts PowerShell de scripts/ restent dans le dépôt Git : ce sont des
# outils pour préparer et vérifier le rendu, pas des livrables du TP.
$fichiers += Get-ChildItem (Join-Path $racine 'sql/tests') -Filter '*.sql' |
             ForEach-Object { 'sql/tests/' + $_.Name }

foreach ($f in $fichiers) {
    $source = Join-Path $racine $f
    if (-not (Test-Path $source)) {
        Write-Host "ATTENTION : $f est absent, il ne sera pas dans le zip" -ForegroundColor Yellow
        continue
    }
    $cible = Join-Path $rendu $f
    New-Item -ItemType Directory -Force (Split-Path -Parent $cible) | Out-Null
    Copy-Item $source $cible
}
Copy-Item $final (Join-Path $rendu 'sql/04_donnees_insert.sql')

# ---------------------------------------------------------------------------
# 4. Zip. Chaque fichier y est ajouté un par un, avec un chemin écrit avec
#    « / » : sous Windows PowerShell 5.1, Compress-Archive et
#    ZipFile.CreateFromDirectory écrivent « \ », ce qui donne sous macOS et
#    Linux des fichiers nommés « sql\01_create.sql » au lieu de dossiers.
# ---------------------------------------------------------------------------
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$zip = Join-Path $exports $NomZip
if (Test-Path $zip) { Remove-Item $zip }
$archive = [System.IO.Compression.ZipFile]::Open($zip, [System.IO.Compression.ZipArchiveMode]::Create)
try {
    Get-ChildItem $rendu -Recurse -File | ForEach-Object {
        $nomEntree = $_.FullName.Substring($rendu.Length + 1).Replace('\', '/')
        [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $_.FullName, $nomEntree,
            [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
    }
} finally { $archive.Dispose() }

Write-Host ''
Get-ChildItem $rendu -Recurse -File | ForEach-Object {
    Write-Host ("  {0,-40} {1,10:N0} Ko" -f $_.FullName.Substring($rendu.Length + 1), ($_.Length / 1KB))
}
Write-Host ''
Write-Host ("Zip prêt : {0} ({1:N1} Mo)" -f $zip, ((Get-Item $zip).Length / 1MB)) -ForegroundColor Green
