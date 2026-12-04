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

Environ 35 secondes de chargement. Le script est rejouable : il vide les tables avant de les remplir.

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

## Tests

Chaque script de `sql/tests/` s'exécute dans une transaction annulée à la fin et affiche `OK` / `KO` pour chaque cas. Il vide d'abord les tables (`vider_base.sql`) pour travailler avec ses propres données. Le `ROLLBACK` final remet les données chargées exactement en place. Pour les lancer :

```powershell
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_01_contraintes.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_02_droits.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_03_triggers_soft_delete.sql
```

Repartir d'une base vide : `docker compose down -v`, puis `docker compose up -d`.

## Connexion (DBeaver ou autre)

- Hôte : `localhost`, port : `5432` (ou `POSTGRES_PORT` du `.env`)
- Base : `marketplace`
- Utilisateur et mot de passe : ceux du `.env`
