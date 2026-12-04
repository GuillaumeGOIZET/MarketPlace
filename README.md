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
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/01_create.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/02_data.sql
docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/03_requetes.sql
```

Repartir d'une base vide : `docker compose down -v`, puis `docker compose up -d`.

## Connexion (DBeaver ou autre)

- Hôte : `localhost`, port : `5432` (ou `POSTGRES_PORT` du `.env`)
- Base : `marketplace`
- Utilisateur et mot de passe : ceux du `.env`
