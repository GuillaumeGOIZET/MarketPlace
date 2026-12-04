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

Chaque script de `sql/tests/` s'exécute dans une transaction annulée à la fin (aucune donnée laissée) et affiche `OK` / `KO` pour chaque cas :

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
