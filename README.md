# TP Marketplace — Base de données PostgreSQL

Base de données d'une marketplace nationale (France) : produits physiques gérés en stock, prestations immatérielles gérées par réservation de créneau. Elle sert quatre applications : GPA B2C, GPA B2B, GPA livraison et GPA API.

## Contenu

| Fichier | Rôle |
|---|---|
| `MCD_MarketPlace_v2.loo` | MCD final (Looping, notation Merise) |
| `docs/MCD_MarketPlace.png` | Image du MCD, exportée depuis Looping |
| `sql/01_create.sql` | Création complète : schémas, tables, droits, triggers, procédures, index, vues |
| `sql/02_data.sql` | Alimentation massive (`INSERT INTO ... SELECT`) |
| `sql/03_requetes.sql` | Requêtes demandées par le sujet |
| `sql/04_donnees_insert.sql` | Export des données en `INSERT INTO` (~140 Mo, dans le zip de rendu seulement) |
| `sql/tests/` | Tests des contraintes, droits, triggers, index et vues |
| `docker-compose.yml` | Serveur PostgreSQL 16 de développement |

![MCD](docs/MCD_MarketPlace.png)

## Choix de conception

### Le modèle

La boutique est une **marketplace** : des fournisseurs (entité `Vendeur`) y vendent deux familles de produits qui ne se gèrent pas de la même façon. Les produits physiques sont **en stock** dans des entrepôts. Les prestations (formations, cours, interventions…) se vendent par **réservation de créneau**.

- **Héritage exclusif (XT) `Produit` → `Produit_Physique` / `Produit_Immateriel`.**
  - Ce qui est commun (nom, prix, TVA, statut) est dans `produit`, et chaque sous-type garde ses caractéristiques propres. Une sous-table a pour clé l'`id_produit` lui-même (relation 1-1).
  - L'exclusivité est garantie par la base : la colonne `type_produit` et une clé étrangère sur le couple `(id_produit, type_produit)` empêchent une prestation d'avoir une fiche « physique ».
  - `stock` pointe vers `produit_physique` et `creneau` vers `produit_immateriel`. Il est donc impossible de mettre une prestation en stock ou de planifier un créneau pour un objet.
- **Caractéristiques en colonnes simples** (couleur, taille, poids, durée d'intervention, nombre d'employés nécessaires…), plutôt qu'une table générique « clé / valeur ». Elles sont connues d'avance, typées, contrôlées par des `CHECK` et faciles à interroger.
- **Rôles applicatifs** dans une table `role` liée aux utilisateurs en N:N : un même compte peut avoir plusieurs rôles (un fournisseur est aussi client).
- **Entité `Adresse`** plutôt qu'un champ texte dans la commande. Un client a plusieurs adresses, et le département sert à découper les tournées.
- **Livraison ↔ Commande en N:N** (`livraison_commande`). Une livraison, c'est-à-dire un arrêt de tournée ou un point relais, regroupe plusieurs commandes, et une commande peut partir en plusieurs colis. Sans cette table, « le nombre de commandes par livraison » (requête 2) vaudrait toujours 1.
- **La ligne de commande copie le nom, le prix HT et la TVA** au moment de l'achat. Si le fournisseur change son prix plus tard, les commandes passées ne bougent pas.
- **Commercial ↔ fournisseur.** Le commercial qui suit une boutique est dans `vendeur.id_commercial` (0 ou 1 commercial). Un commercial demande l'affectation (`demande_affectation`), un admin l'accepte, puis un trigger l'applique.
- **Messagerie** : une simple entité `Message` entre deux utilisateurs, l'expéditeur et le destinataire, avec une date de lecture.

### Types et règles

- **Types** : `NUMERIC(10,2)` pour les montants, valeurs exactes et sans arrondi flottant ; `TIMESTAMPTZ` pour les dates, avec le fuseau horaire ; `INTEGER` pour les quantités et `BOOLEAN` pour les indicateurs.
- **Les données calculables ne sont pas saisies** : `prix_ttc`, `montant_ttc` et `montant_ligne_ttc` sont des colonnes générées, calculées par PostgreSQL et donc jamais incohérentes avec le HT.
- **Les règles métier sont dans la base, pas seulement dans les applications.** Les quatre applications passent par la même base : une règle écrite une fois s'applique à toutes.
  - **`CHECK`** :
    - stock réservé ≤ stock physique ;
    - fin du créneau après son début ;
    - taux de TVA français ;
    - format de l'email, du téléphone et du code postal…
  - **Contraintes d'unicité** :
    - une seule ligne de stock par produit et par entrepôt ;
    - un email unique parmi les comptes actifs ;
    - une seule adresse par défaut par client.
  - **Triggers**, pour les règles qui touchent plusieurs tables : capacité d'un créneau, réservation du stock à la commande, recalcul des montants.

### Les schémas

Les tables sont réparties par domaine métier. Les droits se donnent ensuite par domaine, et chaque application ne voit que ce dont elle a besoin.

| Schéma | Contenu | Applications principales |
|---|---|---|
| `comptes` | Utilisateurs, rôles, adresses, boutiques, demandes d'affectation | Toutes |
| `catalogue` | Produits et leurs sous-types, catégories, avis | B2C (lecture, avis), B2B (gestion) |
| `stock` | Entrepôts, stocks, créneaux | B2B |
| `ventes` | Commandes, lignes, paiements, réservations | B2C |
| `livraison` | Tournées, livreurs affectés, livraisons | Livraison |
| `messagerie` | Messages internes | B2B |
| `outils` | Fonctions communes : soft delete, restauration, `updated_at` | — |

### Les droits

- **Moindre privilège** :
  - un rôle de groupe par application (`r_b2c`, `r_b2b`, `r_livraison`), plus `r_admin` ;
  - les droits par défaut de PostgreSQL sont d'abord retirés à tout le monde (`REVOKE ... FROM PUBLIC`), puis rouverts au cas par cas.
- **La GPA API a sa propre connexion, `api_gpa`.**
  - Elle hérite des droits des trois applications qu'elle relie, mais sans `DELETE`, sans `TRUNCATE` et sans droit de créer ou supprimer des tables.
  - Elle supprime en passant par la procédure `outils.supprimer`, donc toujours en soft delete.
  - Elle est limitée à 50 connexions simultanées et à 30 secondes par requête.
  - Son mot de passe n'est écrit dans aucun fichier du dépôt.

### Le soft delete

- **Pourquoi une colonne plutôt qu'une base en doublon.** Le sujet laissait le choix ; j'ai retenu une colonne `deleted_at` dans chaque table, NULL tant que la ligne est active.
  - Une seule structure à maintenir, au lieu de 25 tables en double et de triggers de copie.
  - Une restauration se fait en un simple `UPDATE`.
  - Les lignes supprimées restent jointes à leur historique : les commandes d'un client supprimé restent lisibles.
- **Le `DELETE` reste utilisable.** Un trigger l'intercepte et le transforme en `deleted_at = now()`. Les applications n'ont rien de spécial à faire.
- **La cascade ne suit que les liens de composition.** Supprimer un produit supprime ses détails et ses liens de catégorie. En revanche, supprimer un client ne supprime pas ses commandes, qui sont de l'historique.
- **La restauration ne ramène que les lignes enfants supprimées en même temps que le parent.** Un enfant supprimé avant, pour une autre raison, reste supprimé.
- **Contrepartie.** Chaque lecture doit filtrer `deleted_at IS NULL`. Les vues `v_<table>_actif` le font pour les applications.

### Limites connues

- **Contrôle par ligne.** La base contrôle les droits table par table, pas ligne par ligne. Qu'un fournisseur ne modifie que ses propres produits est donc vérifié par l'API. La sécurité au niveau des lignes de PostgreSQL (Row Level Security) permettrait de le faire dans la base ; elle n'est pas mise en place.
- **Index volontairement absents.** Quatre clés étrangères ne sont pas indexées, parce que les tables visées sont minuscules ou que ces clés ne servent jamais de critère de recherche (voir la section [Index](#index)).
- **Biais voulus dans les données de test.** Elles contiennent un pic de commandes sur les 8 derniers jours, et l'export fige les dates du jour où il a été fait (voir [Données de test](#données-de-test-02_datasql) et [Export des données](#export-des-données-04_donnees_insertsql)).

## Lancer la base

1. Copier `.env.example` en `.env` et choisir les mots de passe.
2. Démarrer PostgreSQL : `docker compose up -d`
3. Jouer les scripts dans l'ordre :

```powershell
docker compose exec db psql -U marketplace_admin -d marketplace -v ON_ERROR_STOP=1 -f /sql/01_create.sql
docker compose exec db sh /sql/definir_mot_de_passe_api.sh
docker compose exec db psql -U marketplace_admin -d marketplace -v ON_ERROR_STOP=1 -f /sql/02_data.sql
```

La deuxième commande donne au rôle `api_gpa` (connexion de la GPA API) le mot de passe `API_GPA_PASSWORD` du `.env`. Il n'est jamais écrit dans un script commité.

## Données de test (`02_data.sql`)

Environ 40 secondes de chargement. Le script est rejouable : il vide les tables avant de les remplir.

| Domaine | Volumes |
|---|---|
| Comptes | 60 000 utilisateurs (admins, commerciaux, logisticiens, livreurs, fournisseurs, clients), 70 000 rôles, 10 000 vendeurs, ~78 000 adresses, 13 000 demandes d'affectation |
| Catalogue | 50 000 produits (35 000 physiques, 15 000 prestations), ~66 000 liens produit–catégorie, ~30 000 avis |
| Stock | ~10 500 entrepôts, ~43 000 lignes de stock, ~22 000 créneaux |
| Ventes | ~57 000 commandes, ~83 000 lignes, ~60 000 paiements, ~17 000 réservations |
| Livraison | 12 900 tournées, ~18 000 affectations de livreurs, ~33 000 livraisons, ~35 000 liens livraison–commande |
| Messagerie | 80 000 messages |

Seules trois tables de référence restent petites, et c'est voulu : `role` (6 lignes), `mode_paiement` (6) et `categorie` (51).

Comment c'est fait :

- `INSERT INTO ... SELECT ... FROM generate_series(...)` avec des tirages `random()` dans des listes réalistes : vraies villes et codes postaux, rayons, articles…
- Les dates sont calculées à partir de `now()`. Il y a donc toujours des tournées la semaine prochaine et des messages des 7 derniers jours, quel que soit le jour du chargement.
- 15 % des commandes de produits physiques tombent dans les 8 derniers jours, comme un pic de Black Friday ou de Noël. C'est voulu : ce sont elles qui remplissent les tournées de la semaine prochaine (requête 2). Les rapports mensuels montrent donc un mois en cours environ deux fois plus fort que les autres.
- Une réservation de créneau est passée 1 à 20 jours avant la séance. Pour un créneau lointain, celles qui tomberaient dans le futur ne sont pas créées : le créneau n'a reçu qu'une partie de ses réservations.
- Les triggers métier sont désactivés pendant le chargement (`DISABLE TRIGGER USER`). Les clés étrangères, `CHECK` et `UNIQUE` restent actifs. Ce que les triggers auraient fait ligne par ligne est calculé en une requête : montants, stock réservé, créneaux complets. Les triggers sont réactivés en fin de script.
- En fin de script, des requêtes de contrôle affichent le nombre de lignes par table et vérifient les règles métier (stock réservé, capacité des créneaux, montants…). Elles doivent toutes renvoyer 0 anomalie.

## Rôles et droits

| Rôle | Type | Droits |
|---|---|---|
| `r_b2c` | groupe | Compte client, adresses, catalogue (lecture), avis, commandes, paiements, réservations, suivi de livraison |
| `r_b2b` | groupe | Boutique, produits, entrepôts, stocks, créneaux, messagerie interne, demandes d'affectation |
| `r_livraison` | groupe | Commandes (lecture), tournées, affectation des livreurs, livraisons |
| `r_admin` | groupe | `SELECT` / `INSERT` / `UPDATE` / `DELETE` sur tous les schémas (pas de `TRUNCATE`) |
| `api_gpa` | connexion | Hérite de `r_b2c`, `r_b2b` et `r_livraison` : **aucun `DELETE`**, aucune création ou suppression de table |

## Soft delete

Aucune ligne n'est jamais effacée physiquement :

- un `DELETE` est transformé par trigger en `deleted_at = now()` (psql affiche `DELETE 0`) ;
- la suppression se propage aux tables liées en `ON DELETE CASCADE` (produit → détail physique / immatériel, catégories ; commande → lignes ; tournée → livreurs ; livraison → commandes livrées ; utilisateur → rôles) ;
- sans droit `DELETE` (cas de `api_gpa`) : `CALL outils.supprimer('catalogue.produit', 42);`
- restauration, avec les lignes enfants supprimées au même instant : `CALL outils.restaurer('catalogue.produit', 42);`

## Triggers métier

| Trigger | Rôle |
|---|---|
| `trg_ligne_commande_preparer` | Refuse un produit hors vente, fige nom / prix HT / TVA dans la ligne |
| `trg_ligne_commande_reserver_stock` | Réserve le stock dans l'entrepôt le mieux pourvu, refuse si insuffisant |
| `trg_commande_recalculer_montants` | Recalcule les totaux HT / TVA / TTC de la commande |
| `trg_commande_mouvement_stock` | Libère le stock (annulation) ou le sort de l'entrepôt (expédition) |
| `trg_reservation_controler_capacite` | Refuse une réservation au-delà de la capacité du créneau |
| `trg_reservation_maj_statut_creneau` | Passe le créneau à « complet » / « ouvert » |
| `trg_demande_affectation_controler` / `_appliquer` | Traitement unique d'une demande, affectation du commercial |

## Index

En plus des index créés automatiquement par les clés primaires et les contraintes `UNIQUE`, la section 9 de `01_create.sql` ajoute **34 index** :

- **23 index sur des clés étrangères.** PostgreSQL ne les indexe pas tout seul. Ils servent aux jointures et aux triggers. Quatre clés étrangères ne sont volontairement pas indexées ; la raison est donnée en commentaire.
- **Des index composites** pour les listes triées : historique de commandes d'un client, boîte de réception, prochains créneaux.
- **5 index partiels**, qui ne contiennent qu'une partie des lignes : produits en vente, commandes à traiter, avis à modérer, stocks en alerte, messages non lus.
- **1 index GIN trigramme** (extension `pg_trgm`, installée dans le schéma `outils`) pour la recherche `nom ILIKE '%mot%'`.

`sql/tests/test_04_index.sql` mesure 13 requêtes avec `EXPLAIN ANALYZE`, avec puis sans ces index. Les index sont supprimés dans une transaction annulée à la fin, donc la base n'est pas modifiée. Résultats sur les données de test :

| Requête | Sans index | Avec index | Gain |
|---|---|---|---|
| Requête 1 : fournisseurs d'un commercial | 1,4 ms | 0,03 ms | ×46 |
| Requête 2 : tournées de la semaine prochaine | 18,6 ms | 6,2 ms | ×3 |
| Requête 3 : messages des 7 derniers jours | 22,2 ms | 4,5 ms | ×5 |
| Recherche « cocotte » entre 20 et 60 € | 49,8 ms | 2,8 ms | ×18 |
| Lignes d'une commande | 6,9 ms | 0,01 ms | ×687 |
| Boîte de réception (20 derniers messages) | 7,1 ms | 0,02 ms | ×353 |
| Ajout d'une ligne de commande (triggers) | 13,3 ms | 1,0 ms | ×13 |

Contrepartie : chaque écriture doit aussi mettre les index à jour. Le chargement de `02_data.sql` passe d'environ 34 s à 41 s.

## Vues

La section 10 de `01_create.sql` crée deux familles de vues.

**3 vues métier**, en lecture seule. Elles s'exécutent avec les droits de leur propriétaire : un client peut lire `v_produit_complet` sans avoir accès aux tables `stock` qu'elle utilise.

| Vue | Contenu | Lue par |
|---|---|---|
| `catalogue.v_produit_complet` | Un produit par ligne avec toutes ses caractéristiques : boutique, catégories, colonnes physiques (poids, dimensions, couleur, taille, stock disponible) ou immatérielles (durée, mode, personnel nécessaire, prochain créneau), note moyenne, et une colonne `caracteristiques` en texte (« Poids : 2,397 kg \| Couleur : Noir \| … ») | `r_b2c`, `r_b2b`, `r_admin` |
| `livraison.v_tournee_semaine_prochaine` | Tournées du lundi au dimanche de la semaine prochaine, livreurs affectés, une ligne par livraison avec son nombre de commandes et le total de la tournée | `r_livraison`, `r_admin` |
| `comptes.v_portefeuille_commercial` | Fournisseurs suivis par chaque commercial, avec la date d'affectation et le nombre de produits en vente | `r_b2b`, `r_admin` |

**25 vues `v_<table>_actif`**, une par table : `SELECT * FROM table WHERE deleted_at IS NULL`. Elles servent aux applications, qui n'ont ainsi pas à penser au filtre du soft delete.

- Elles sont créées avec `security_invoker = true` : on y a exactement les droits qu'on a sur la table. La section 11.7 recopie ces droits table par table.
- Elles acceptent `INSERT`, `UPDATE` et `DELETE`. Un `DELETE` sur la vue passe par le trigger de la table et devient un soft delete.
- `WITH CHECK OPTION` refuse une écriture qui ferait sortir la ligne de la vue, par exemple `UPDATE … SET deleted_at = now()`. Pour supprimer, on passe par `DELETE` ou `outils.supprimer`.

`sql/tests/test_05_vues.sql` vérifie le contenu des vues, le soft delete et la restauration au travers d'une vue, et les droits de chaque rôle.

## Requêtes du sujet (`03_requetes.sql`)

| N° | Requête | Comment |
|---|---|---|
| 1 | Fournisseurs d'un commercial | L'id est dans un `WITH parametre AS (SELECT 21 AS id_commercial)` en tête de requête. Le script vérifie que l'id est bien celui d'un commercial. |
| 2 | Tournées de la semaine prochaine | Du lundi au dimanche suivants, dans l'ordre chronologique. Une ligne par livraison avec son nombre de commandes et le total de la tournée. 2 bis : une ligne par tournée. |
| 3 | Rapport messagerie, 7 derniers jours | Synthèse (volumes, taux de lecture, délai moyen de lecture), détail jour par jour, tableau croisé « qui écrit à qui » par rôle, 10 utilisateurs les plus actifs. |
| 4 | Tous les produits et leurs caractéristiques | 4.1 en colonnes, 4.2 en une chaîne lisible. Les deux lisent la vue `catalogue.v_produit_complet`. |
| 5 | Soft delete et restauration | Suppression d'un produit par un `DELETE` ordinaire, cascade vers ses tables liées, restauration refusée d'une ligne enfant seule, puis restauration du produit. Une catégorie retirée la veille reste retirée. Le tout est annulé par `ROLLBACK` à la fin. |
| Bonus | Rapports et pivots | CA mensuel physique / prestations avec total (`ROLLUP`), top 10 des boutiques (`rank()`), commandes par département et par statut, remplissage des créneaux par type et mode. |

Les pivots sont écrits avec `count(*) FILTER (WHERE ...)` : un agrégat par colonne. Les dates sont relatives au jour d'exécution, donc les résultats ne sont jamais vides.

Le script s'exécute en environ 8 secondes. Il fonctionne aussi tel quel dans DBeaver, car il n'utilise aucune commande propre à psql. Sa sortie fait environ 40 Mo, parce que la requête 4 liste les ~49 000 produits deux fois. Pour l'enregistrer dans un fichier :

```powershell
docker compose exec -T db sh -c "psql -U marketplace_admin -d marketplace -a -f /sql/03_requetes.sql 2>&1" | Out-File -Encoding utf8 exports/resultats_requetes.txt
```

`-a` affiche chaque requête et ses commentaires avant son résultat. Le dossier `exports/` n'est pas versionné.

## Export des données (`04_donnees_insert.sql`)

Les données de test sont exportées avec `pg_dump` en `INSERT INTO`, par paquets de 1 000 lignes, avec le nom des colonnes. Les triggers sont désactivés pendant l'import, car les données sont déjà cohérentes. Le nombre de lignes de chaque table est noté en tête du fichier.

Pour charger l'export, à la place de `02_data.sql`, après `01_create.sql` :

```powershell
docker compose exec db psql -U marketplace_admin -d marketplace -v ON_ERROR_STOP=1 -f /sql/04_donnees_insert.sql
```

L'export fige les dates du jour où il a été fait. Rejoué plus tard, « la semaine prochaine » de la requête 2 peut être vide. Pour une démonstration à jour, recharger plutôt `02_data.sql`.

L'ensemble a été rejoué sur un serveur PostgreSQL neuf, dans l'ordre :

1. création de la base, puis connexion de `api_gpa` avec son mot de passe ;
2. chargement des données : les 11 contrôles de cohérence ne trouvent aucune anomalie, et chaque table compte entre 10 000 et 100 000 lignes, hors tables de référence ;
3. les 5 scripts de test, puis les requêtes du sujet ;
4. dans une base neuve, import de l'export, avec le même nombre de lignes par table qu'à l'origine.

Tout s'est exécuté sans erreur.

(Les scripts PowerShell qui préparent le zip et font ce rejeu, `scripts/preparer_rendu.ps1` et `scripts/verifier_base_vierge.ps1`, sont dans le dépôt Git mais pas dans le rendu.)

## Tests

Chaque script de `sql/tests/` s'exécute dans une transaction annulée à la fin et affiche `OK` / `KO` pour chaque cas. Les tests 01 à 03 vident d'abord les tables (`vider_base.sql`) pour travailler avec leurs propres données ; les tests 04 et 05 utilisent les données chargées. Le `ROLLBACK` final remet la base exactement en place. Pour les lancer :

```powershell
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_01_contraintes.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_02_droits.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_03_triggers_soft_delete.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_04_index.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_05_vues.sql
```

Repartir d'une base vide : `docker compose down -v`, puis `docker compose up -d`.

## Connexion (DBeaver ou autre)

- Hôte : `localhost`, port : `5432` (ou `POSTGRES_PORT` du `.env`)
- Base : `marketplace`
- Utilisateur et mot de passe : ceux du `.env`
