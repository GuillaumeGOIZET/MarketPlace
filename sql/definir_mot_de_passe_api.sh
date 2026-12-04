#!/bin/sh
# ---------------------------------------------------------------------------
# TP Marketplace - Définit le mot de passe de la connexion API (rôle api_gpa).
#
# Le mot de passe n'est jamais écrit dans un fichier commité : il est lu dans
# la variable API_GPA_PASSWORD du fichier .env (transmise au conteneur par
# docker-compose).
#
# À lancer après 01_create.sql, depuis le dossier du projet :
#   docker compose exec db sh /sql/definir_mot_de_passe_api.sh
# ---------------------------------------------------------------------------
set -e

: "${API_GPA_PASSWORD:?La variable API_GPA_PASSWORD est absente du fichier .env}"

# :'mdp' est remplacé par psql par la valeur correctement échappée de la
# variable mdp (pas de risque d'injection si le mot de passe contient une ').
echo "ALTER ROLE api_gpa PASSWORD :'mdp';" \
  | psql -v ON_ERROR_STOP=1 -q -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v mdp="$API_GPA_PASSWORD"

echo "Mot de passe de api_gpa défini."
