# TP Marketplace — Base de données PostgreSQL

Base de données d'une marketplace nationale (France) : produits physiques gérés en stock, prestations immatérielles gérées par réservation de créneau. Elle sert quatre applications : GPA B2C, GPA B2B, GPA livraison et GPA API.

## Contenu

| Fichier | Rôle |
|---|---|
| `MCD_MarketPlace_v2.loo` | MCD final (Looping, notation Merise) |
| `sql/01_create.sql` | Création complète : schémas, tables, droits, triggers, procédures, index, vues |
| `sql/02_data.sql` | Alimentation massive (`INSERT INTO`) |
| `sql/03_requetes.sql` | Requêtes demandées par le sujet |
| `docker-compose.yml` | Serveur PostgreSQL 16 de développement |

## Lancer la base

1. Copier `.env.example` en `.env` et choisir les mots de passe.
2. Démarrer PostgreSQL : `docker compose up -d`
3. Jouer les scripts dans l'ordre :

```powershell
docker compose exec db psql -U marketplace_admin -d marketplace -v ON_ERROR_STOP=1 -f /sql/01_create.sql
docker compose exec db sh /sql/definir_mot_de_passe_api.sh
docker compose exec db psql -U marketplace_admin -d marketplace -v ON_ERROR_STOP=1 -f /sql/02_data.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/03_requetes.sql
```

La deuxième commande donne au rôle `api_gpa` (connexion de la GPA API) le mot de passe `API_GPA_PASSWORD` du `.env`. Il n'est jamais écrit dans un script commité.

## Données de test (`02_data.sql`)

Environ 40 secondes de chargement. Le script est rejouable : il vide les tables avant de les remplir.

| Domaine | Volumes |
|---|---|
| Comptes | 60 000 utilisateurs (admins, commerciaux, logisticiens, livreurs, fournisseurs, clients), 70 000 rôles, 10 000 vendeurs, ~78 000 adresses, 13 000 demandes d'affectation |
| Catalogue | 50 000 produits (35 000 physiques, 15 000 prestations), ~66 000 liens produit–catégorie, ~30 000 avis |
| Stock | ~10 500 entrepôts, ~43 000 lignes de stock, ~22 000 créneaux |
| Ventes | ~59 000 commandes, ~85 000 lignes, ~61 000 paiements, ~19 000 réservations |
| Livraison | 12 900 tournées, ~18 000 affectations de livreurs, ~33 000 livraisons, ~35 000 liens livraison–commande |
| Messagerie | 80 000 messages |

Seules trois tables de référence restent petites, et c'est voulu : `role` (6 lignes), `mode_paiement` (6) et `categorie` (51).

Comment c'est fait :

- `INSERT INTO ... SELECT ... FROM generate_series(...)` avec des tirages `random()` dans des listes réalistes : vraies villes et codes postaux, rayons, articles…
- Les dates sont calculées à partir de `now()`. Il y a donc toujours des tournées la semaine prochaine et des messages des 7 derniers jours, quel que soit le jour du chargement.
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

## Tests

Chaque script de `sql/tests/` s'exécute dans une transaction annulée à la fin et affiche `OK` / `KO` pour chaque cas. Il vide d'abord les tables (`vider_base.sql`) pour travailler avec ses propres données. Le `ROLLBACK` final remet les données chargées exactement en place. Pour les lancer :

```powershell
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_01_contraintes.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_02_droits.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_03_triggers_soft_delete.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_04_index.sql
```

Repartir d'une base vide : `docker compose down -v`, puis `docker compose up -d`.

## Connexion (DBeaver ou autre)

- Hôte : `localhost`, port : `5432` (ou `POSTGRES_PORT` du `.env`)
- Base : `marketplace`
- Utilisateur et mot de passe : ceux du `.env`
