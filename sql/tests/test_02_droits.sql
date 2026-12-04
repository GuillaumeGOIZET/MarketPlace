-- ===========================================================================
-- Test des droits (étape 4) : chaque rôle peut faire ce dont son application
-- a besoin, et rien d'autre. Tout est annulé à la fin (ROLLBACK).
--   docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_02_droits.sql
-- ===========================================================================
BEGIN;
\ir vider_base.sql

-- Quelques lignes pour que les requetes aient une cible (inserees en admin)
INSERT INTO comptes.utilisateur (id_utilisateur, nom, prenom, email, mot_de_passe_hash)
VALUES (1, 'Martin', 'Alice', 'alice@test.fr', 'x'), (2, 'Durand', 'Bob', 'bob@test.fr', 'x');
INSERT INTO comptes.vendeur (id_vendeur, id_utilisateur, nom_boutique) VALUES (1, 2, 'Boutique Bob');
INSERT INTO catalogue.produit (id_produit, id_vendeur, nom, prix_ht, type_produit) VALUES (1, 1, 'T-shirt', 10, 'physique');
INSERT INTO messagerie.message (id_message, id_expediteur, id_destinataire, sujet, contenu) VALUES (1, 1, 2, 'S', 'C');
-- Recale les compteurs IDENTITY apres les id saisis a la main
SELECT setval(pg_get_serial_sequence('catalogue.produit', 'id_produit'), 1),
       setval(pg_get_serial_sequence('messagerie.message', 'id_message'), 1);

DO $$
DECLARE
    -- role | description | requete | doit_reussir
    t text[][] := ARRAY[
      ['api_gpa',     'lire les produits',               'SELECT count(*) FROM catalogue.produit', 'oui'],
      ['api_gpa',     'creer un utilisateur',            $q$INSERT INTO comptes.utilisateur (id_utilisateur, nom, prenom, email, mot_de_passe_hash) VALUES (10, 'N', 'P', 'n@test.fr', 'x')$q$, 'oui'],
      ['api_gpa',     'modifier un produit',             'UPDATE catalogue.produit SET prix_ht = 12 WHERE id_produit = 1', 'oui'],
      ['api_gpa',     'lire la messagerie',              'SELECT count(*) FROM messagerie.message', 'oui'],
      ['api_gpa',     'planifier une tournee',           $q$INSERT INTO livraison.tournee (date_tournee, zone) VALUES (current_date + 7, '49')$q$, 'oui'],
      ['api_gpa',     'DELETE un produit',               'DELETE FROM catalogue.produit WHERE id_produit = 1', 'non'],
      ['api_gpa',     'DELETE un message',               'DELETE FROM messagerie.message WHERE id_message = 1', 'non'],
      ['api_gpa',     'TRUNCATE une table',              'TRUNCATE messagerie.message', 'non'],
      ['api_gpa',     'creer une table',                 'CREATE TABLE catalogue.pirate (id int)', 'non'],
      ['api_gpa',     'supprimer une table',             'DROP TABLE messagerie.message', 'non'],
      ['api_gpa',     'creer une table dans public',     'CREATE TABLE public.pirate (id int)', 'non'],
      ['api_gpa',     'creer un role',                   'CREATE ROLE pirate', 'non'],
      ['r_b2c',       'lire le catalogue',               'SELECT count(*) FROM catalogue.produit', 'oui'],
      ['r_b2c',       'poster un avis',                  $q$INSERT INTO catalogue.commentaire (id_utilisateur, id_produit, note) VALUES (1, 1, 5)$q$, 'oui'],
      ['r_b2c',       'lire la messagerie interne',      'SELECT count(*) FROM messagerie.message', 'non'],
      ['r_b2c',       'modifier un prix',                'UPDATE catalogue.produit SET prix_ht = 1 WHERE id_produit = 1', 'non'],
      ['r_b2c',       'creer une tournee',               $q$INSERT INTO livraison.tournee (date_tournee, zone) VALUES (current_date, '49')$q$, 'non'],
      ['r_b2b',       'creer un produit',                $q$INSERT INTO catalogue.produit (id_vendeur, nom, prix_ht, type_produit) VALUES (1, 'Pull', 30, 'physique')$q$, 'oui'],
      ['r_b2b',       'envoyer un message',              $q$INSERT INTO messagerie.message (id_expediteur, id_destinataire, sujet, contenu) VALUES (2, 1, 'Re', 'Ok')$q$, 'oui'],
      ['r_b2b',       'creer une commande',              $q$INSERT INTO ventes.commande (id_utilisateur, id_adresse) VALUES (1, 1)$q$, 'non'],
      ['r_b2b',       'lire les livraisons',             'SELECT count(*) FROM livraison.livraison', 'non'],
      ['r_livraison', 'lire les commandes',              'SELECT count(*) FROM ventes.commande', 'oui'],
      ['r_livraison', 'affecter un livreur',             $q$INSERT INTO livraison.tournee (id_tournee, date_tournee, zone) VALUES (500, current_date, '49'); INSERT INTO livraison.tournee_livreur VALUES (500, 1)$q$, 'oui'],
      ['r_livraison', 'lire les produits',               'SELECT count(*) FROM catalogue.produit', 'non'],
      ['r_livraison', 'lire la messagerie',              'SELECT count(*) FROM messagerie.message', 'non'],
      ['r_admin',     'DELETE un message',               'DELETE FROM messagerie.message WHERE id_message = 1', 'oui'],
      ['r_admin',     'TRUNCATE une table',              'TRUNCATE messagerie.message', 'non']
    ];
    i int; reussi boolean; nb_ok int := 0; msg text;
BEGIN
    FOR i IN 1 .. array_length(t, 1) LOOP
        BEGIN
            EXECUTE format('SET ROLE %I', t[i][1]);
            EXECUTE t[i][3];
            reussi := true; msg := 'autorise';
            RESET ROLE;
        EXCEPTION WHEN OTHERS THEN
            RESET ROLE;
            reussi := false; msg := SQLERRM;
        END;
        IF reussi = (t[i][4] = 'oui') THEN
            nb_ok := nb_ok + 1;
            RAISE NOTICE 'OK  % % -> %', rpad(t[i][1], 12), rpad(t[i][2], 30), msg;
        ELSE
            RAISE NOTICE 'KO  % % -> % (attendu : %)', rpad(t[i][1], 12), rpad(t[i][2], 30), msg,
                CASE WHEN t[i][4] = 'oui' THEN 'autorise' ELSE 'refuse' END;
        END IF;
    END LOOP;
    RAISE NOTICE '=== % / % comportements conformes ===', nb_ok, array_length(t, 1);
END $$;

ROLLBACK;
