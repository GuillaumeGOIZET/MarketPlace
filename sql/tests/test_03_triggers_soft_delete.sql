-- ===========================================================================
-- Test des triggers et du soft delete (étape 5) : updated_at, prix figé,
-- montants, réservation et mouvements de stock, capacité des créneaux,
-- demandes d'affectation, suppression / restauration en cascade, droits de
-- l'API. Tout est annulé à la fin (ROLLBACK).
--   docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_03_triggers_soft_delete.sql
-- ===========================================================================
\set QUIET on
\pset tuples_only on
BEGIN;
\ir vider_base.sql

-- Outils de test (fonctions temporaires, disparaissent a la fin de la session)
CREATE FUNCTION pg_temp.verifie(libelle text, condition boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    RAISE NOTICE '% %', CASE WHEN condition THEN 'OK ' ELSE 'KO ' END, libelle;
END $$;

CREATE FUNCTION pg_temp.doit_echouer(libelle text, requete text, attendu text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        EXECUTE requete;
        RESET ROLE;
        RAISE NOTICE 'KO  % (accepte alors qu''il devait etre refuse)', libelle;
    EXCEPTION WHEN OTHERS THEN
        RESET ROLE;
        RAISE NOTICE '%  % -> %', CASE WHEN SQLERRM ILIKE '%' || attendu || '%' THEN 'OK ' ELSE 'KO ' END, libelle, SQLERRM;
    END;
END $$;

-- ---------------------------------------------------------------- donnees
INSERT INTO comptes.utilisateur (id_utilisateur, nom, prenom, email, mot_de_passe_hash, updated_at) VALUES
 (1, 'Martin', 'Alice', 'alice@test.fr', 'x', '2020-01-01'),
 (2, 'Durand', 'Bob', 'bob@test.fr', 'x', '2020-01-01'),
 (3, 'Petit', 'Chloe', 'chloe@test.fr', 'x', '2020-01-01'),
 (4, 'Roux', 'David', 'david@test.fr', 'x', '2020-01-01');
INSERT INTO comptes.adresse (id_adresse, id_utilisateur, adresse, code_postal, ville, departement) VALUES (1, 1, '1 rue A', '49000', 'Angers', '49');
INSERT INTO comptes.vendeur (id_vendeur, id_utilisateur, nom_boutique) VALUES (1, 2, 'Boutique Bob');
INSERT INTO catalogue.produit (id_produit, id_vendeur, nom, prix_ht, taux_tva, type_produit, statut) VALUES
 (1, 1, 'T-shirt', 10.00, 20, 'physique', 'actif'),
 (2, 1, 'Cours SQL', 100.00, 20, 'immateriel', 'actif'),
 (3, 1, 'Pull (brouillon)', 30.00, 20, 'physique', 'brouillon');
INSERT INTO catalogue.produit_physique (id_produit, poids, reference_sku) VALUES (1, 0.2, 'TS-1'), (3, 0.5, 'PU-1');
INSERT INTO catalogue.produit_immateriel (id_produit, type_ressource, duree_intervention_minutes, mode_prestation) VALUES (2, 'cours', 90, 'presentiel');
INSERT INTO catalogue.categorie (id_categorie, nom) VALUES (1, 'Vetements'), (2, 'Promo');
INSERT INTO catalogue.produit_categorie VALUES (1, 1), (1, 2);
INSERT INTO stock.entrepot (id_entrepot, id_vendeur, nom, adresse, code_postal, ville) VALUES
 (1, 1, 'Depot Angers', '2 rue B', '49000', 'Angers'), (2, 1, 'Depot Nantes', '3 rue C', '44000', 'Nantes');
INSERT INTO stock.stock (id_entrepot, id_produit, quantite_physique) VALUES (1, 1, 10), (2, 1, 4);
INSERT INTO stock.creneau (id_creneau, id_produit, date_debut, date_fin, capacite, lieu) VALUES (1, 2, now() + interval '7 days', now() + interval '7 days 90 minutes', 3, 'Angers');
INSERT INTO messagerie.message (id_expediteur, id_destinataire, sujet, contenu) VALUES (2, 3, 'Bonjour', 'Test');

-- Recale tous les compteurs IDENTITY sur le plus grand id (utile apres des id saisis a la main)
DO $$
DECLARE s record; v bigint;
BEGIN
    FOR s IN SELECT n.nspname, c.relname, a.attname FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE a.attidentity <> '' AND n.nspname IN ('comptes','catalogue','stock','ventes','livraison','messagerie') LOOP
        EXECUTE format('SELECT coalesce(max(%I), 0) FROM %I.%I', s.attname, s.nspname, s.relname) INTO v;
        PERFORM setval(pg_get_serial_sequence(format('%I.%I', s.nspname, s.relname), s.attname), greatest(v, 1), v > 0);
    END LOOP;
END $$;

\echo
\echo '=== updated_at ==='
UPDATE comptes.utilisateur SET telephone = '0612345678' WHERE id_utilisateur = 1;
SELECT pg_temp.verifie('updated_at passe de 2020 a maintenant', (SELECT updated_at = now() FROM comptes.utilisateur WHERE id_utilisateur = 1));
SELECT pg_temp.verifie('les lignes non modifiees gardent 2020', (SELECT updated_at < '2021-01-01' FROM comptes.utilisateur WHERE id_utilisateur = 2));

\echo
\echo '=== ligne de commande : prix fige, montants, reservation de stock ==='
INSERT INTO ventes.commande (id_commande, id_utilisateur, id_adresse) VALUES (1, 1, 1);
INSERT INTO ventes.ligne_commande (id_ligne, id_commande, id_produit, quantite) VALUES (1001, 1, 1, 3);
SELECT pg_temp.verifie('nom, prix HT et TVA copies depuis le produit', (SELECT nom_produit = 'T-shirt' AND prix_unitaire_ht = 10 AND taux_tva = 20 FROM ventes.ligne_commande WHERE id_ligne = 1001));
SELECT pg_temp.verifie('commande : 30 HT + 6 TVA = 36 TTC', (SELECT montant_ht = 30 AND montant_tva = 6 AND montant_ttc = 36 FROM ventes.commande WHERE id_commande = 1));
SELECT pg_temp.verifie('3 unites reservees dans le depot le mieux pourvu (Angers)', (SELECT quantite_reservee = 3 FROM stock.stock WHERE id_entrepot = 1) AND (SELECT quantite_reservee = 0 FROM stock.stock WHERE id_entrepot = 2));
UPDATE catalogue.produit SET prix_ht = 15 WHERE id_produit = 1;
SELECT pg_temp.verifie('changer le prix du produit ne change pas la commande passee', (SELECT montant_ttc = 36 FROM ventes.commande WHERE id_commande = 1));
SELECT pg_temp.doit_echouer('8 unites : aucun depot n''a assez (7 et 4)', 'INSERT INTO ventes.ligne_commande (id_commande, id_produit, quantite) VALUES (1, 1, 8)', 'Stock insuffisant');
SELECT pg_temp.doit_echouer('produit en brouillon', 'INSERT INTO ventes.ligne_commande (id_commande, id_produit, quantite) VALUES (1, 3, 1)', 'pas en vente');
INSERT INTO ventes.ligne_commande (id_ligne, id_commande, id_produit, quantite) VALUES (1002, 1, 1, 4);
SELECT pg_temp.verifie('ajout de 4 unites : totaux recalcules (30 + 60 HT)', (SELECT montant_ht = 90 FROM ventes.commande WHERE id_commande = 1));

\echo
\echo '=== mouvements de stock au changement de statut ==='
INSERT INTO ventes.commande (id_commande, id_utilisateur, id_adresse) VALUES (2, 1, 1);
INSERT INTO ventes.ligne_commande (id_commande, id_produit, quantite) VALUES (2, 1, 2);
SELECT pg_temp.verifie('la ligne memorise son depot (id_stock)', (SELECT bool_and(id_stock IS NOT NULL) FROM ventes.ligne_commande WHERE id_commande IN (1, 2)));
SELECT pg_temp.verifie('stock reserve total = 3 + 4 + 2 = 9', (SELECT sum(quantite_reservee) = 9 FROM stock.stock WHERE id_produit = 1));
UPDATE ventes.commande SET statut = 'annulee' WHERE id_commande = 2;
SELECT pg_temp.verifie('annulation : les 2 unites sont liberees (reserve = 7)', (SELECT sum(quantite_reservee) = 7 FROM stock.stock WHERE id_produit = 1));
SELECT pg_temp.verifie('liberees dans le bon depot (Nantes revient a 0 reserve)', (SELECT quantite_reservee = 0 FROM stock.stock WHERE id_entrepot = 2) AND (SELECT quantite_reservee = 7 FROM stock.stock WHERE id_entrepot = 1));
UPDATE ventes.commande SET statut = 'expediee' WHERE id_commande = 1;
SELECT pg_temp.verifie('expedition : 7 unites sortent (physique 14 -> 7, reserve 0)', (SELECT sum(quantite_physique) = 7 AND sum(quantite_reservee) = 0 FROM stock.stock WHERE id_produit = 1));

\echo
\echo '=== capacite des creneaux ==='
INSERT INTO ventes.commande (id_commande, id_utilisateur, id_adresse, mode_livraison) VALUES (3, 1, 1, 'sans_livraison');
INSERT INTO ventes.ligne_commande (id_ligne, id_commande, id_produit, quantite) VALUES (1010, 3, 2, 3);
INSERT INTO ventes.reservation (id_reservation, id_creneau, id_utilisateur, id_ligne, nombre_places) VALUES (2001, 1, 1, 1010, 2);
SELECT pg_temp.doit_echouer('2 places de plus alors qu''il en reste 1', 'INSERT INTO ventes.reservation (id_creneau, id_utilisateur, id_ligne, nombre_places) VALUES (1, 1, 1010, 2)', 'complet');
INSERT INTO ventes.reservation (id_reservation, id_creneau, id_utilisateur, id_ligne, nombre_places) VALUES (2002, 1, 1, 1010, 1);
SELECT pg_temp.verifie('3 places sur 3 : creneau complet', (SELECT statut = 'complet' FROM stock.creneau WHERE id_creneau = 1));
UPDATE ventes.reservation SET statut = 'annulee' WHERE id_reservation = 2002;
SELECT pg_temp.verifie('une annulation rouvre le creneau', (SELECT statut = 'ouvert' FROM stock.creneau WHERE id_creneau = 1));
SELECT pg_temp.doit_echouer('reserver avec la ligne d''un t-shirt', 'INSERT INTO ventes.reservation (id_creneau, id_utilisateur, id_ligne, nombre_places) VALUES (1, 1, 1001, 1)', 'ne correspond pas');

\echo
\echo '=== demandes d''affectation ==='
INSERT INTO comptes.demande_affectation (id_demande, id_commercial, id_vendeur) VALUES (1, 3, 1), (2, 4, 1);
UPDATE comptes.demande_affectation SET statut = 'acceptee' WHERE id_demande = 1;
SELECT pg_temp.verifie('demande acceptee : Chloe devient la commerciale de la boutique', (SELECT id_commercial = 3 FROM comptes.vendeur WHERE id_vendeur = 1));
SELECT pg_temp.verifie('date de traitement renseignee automatiquement', (SELECT date_traitement IS NOT NULL FROM comptes.demande_affectation WHERE id_demande = 1));
SELECT pg_temp.verifie('la demande concurrente est refusee automatiquement', (SELECT statut = 'refusee' AND date_traitement IS NOT NULL FROM comptes.demande_affectation WHERE id_demande = 2));
SELECT pg_temp.doit_echouer('retraiter une demande deja acceptee', 'UPDATE comptes.demande_affectation SET statut = ''refusee'' WHERE id_demande = 1', 'été traitée');

\echo
\echo '=== soft delete et restauration ==='
UPDATE catalogue.produit_categorie SET deleted_at = '2025-01-01' WHERE id_produit = 1 AND id_categorie = 2;  -- supprime avant, pour une autre raison
DELETE FROM catalogue.produit WHERE id_produit = 1;
SELECT pg_temp.verifie('DELETE : le produit est toujours la, avec deleted_at', (SELECT deleted_at = now() FROM catalogue.produit WHERE id_produit = 1));
SELECT pg_temp.verifie('cascade : produit_physique supprime au meme instant', (SELECT deleted_at = now() FROM catalogue.produit_physique WHERE id_produit = 1));
SELECT pg_temp.verifie('cascade : classement Vetements supprime au meme instant', (SELECT deleted_at = now() FROM catalogue.produit_categorie WHERE id_produit = 1 AND id_categorie = 1));
SELECT pg_temp.verifie('pas de cascade vers le stock (historique conserve)', (SELECT bool_and(deleted_at IS NULL) FROM stock.stock WHERE id_produit = 1));
CALL outils.restaurer('catalogue.produit', 1);
SELECT pg_temp.verifie('restauration : produit et produit_physique actifs', (SELECT p.deleted_at IS NULL AND pp.deleted_at IS NULL FROM catalogue.produit p JOIN catalogue.produit_physique pp USING (id_produit) WHERE id_produit = 1));
SELECT pg_temp.verifie('restauration : classement Vetements revient', (SELECT deleted_at IS NULL FROM catalogue.produit_categorie WHERE id_produit = 1 AND id_categorie = 1));
SELECT pg_temp.verifie('le classement Promo supprime avant reste supprime', (SELECT deleted_at = '2025-01-01' FROM catalogue.produit_categorie WHERE id_produit = 1 AND id_categorie = 2));
DELETE FROM ventes.commande WHERE id_commande = 1;
SELECT pg_temp.verifie('commande supprimee : ses lignes aussi, totaux a 0', (SELECT montant_ttc = 0 FROM ventes.commande WHERE id_commande = 1) AND (SELECT bool_and(deleted_at IS NOT NULL) FROM ventes.ligne_commande WHERE id_commande = 1));
SELECT pg_temp.doit_echouer('restaurer une ligne dont la commande est supprimee', 'CALL outils.restaurer(''ventes.ligne_commande'', 1001)', 'restaurez-la d''abord');
CALL outils.restaurer('ventes.commande', 1);
SELECT pg_temp.verifie('commande restauree : lignes revenues, totaux recalcules (108 TTC)', (SELECT montant_ttc = 108 FROM ventes.commande WHERE id_commande = 1));
DELETE FROM comptes.utilisateur WHERE id_utilisateur = 4;
INSERT INTO comptes.utilisateur (nom, prenom, email, mot_de_passe_hash) VALUES ('Roux', 'David', 'DAVID@test.fr', 'x');
SELECT pg_temp.verifie('email d''un compte supprime reutilisable (casse ignoree)', (SELECT count(*) = 2 FROM comptes.utilisateur WHERE lower(email) = 'david@test.fr'));
SELECT pg_temp.doit_echouer('email deja pris par un compte actif', 'INSERT INTO comptes.utilisateur (nom, prenom, email, mot_de_passe_hash) VALUES (''X'', ''Y'', ''Alice@Test.fr'', ''x'')', 'uq_utilisateur_email_actif');

\echo
\echo '=== droits : API et groupes ==='
SELECT pg_temp.doit_echouer('api_gpa : DELETE direct', 'SET ROLE api_gpa; DELETE FROM catalogue.produit WHERE id_produit = 2', 'permission denied');
SET ROLE api_gpa;
CALL outils.supprimer('catalogue.produit', 2);
RESET ROLE;
SELECT pg_temp.verifie('api_gpa : supprimer() fait un soft delete avec cascade', (SELECT p.deleted_at IS NOT NULL AND pi.deleted_at IS NOT NULL FROM catalogue.produit p JOIN catalogue.produit_immateriel pi USING (id_produit) WHERE id_produit = 2));
SET ROLE api_gpa;
CALL outils.restaurer('catalogue.produit', 2);
RESET ROLE;
SELECT pg_temp.verifie('api_gpa : restaurer() fonctionne', (SELECT deleted_at IS NULL FROM catalogue.produit WHERE id_produit = 2));
SET ROLE r_b2c;
INSERT INTO ventes.ligne_commande (id_commande, id_produit, quantite) VALUES (3, 1, 1);
RESET ROLE;
SELECT pg_temp.verifie('client (r_b2c) : sa commande reserve le stock sans droit sur stock.stock', (SELECT sum(quantite_reservee) = 1 FROM stock.stock WHERE id_produit = 1));
SELECT pg_temp.doit_echouer('client : supprimer un message (pas de droit sur la table)', 'SET ROLE r_b2c; CALL outils.supprimer(''messagerie.message'', 1)', 'permission denied');
SELECT pg_temp.doit_echouer('client : appeler directement une fonction de trigger', 'SET ROLE r_b2c; SELECT ventes.fn_commande_mouvement_stock()', 'permission denied');

ROLLBACK;
