-- ===========================================================================
-- Test des vues (étape 8) : contenu des vues métier, vues v_<table>_actif
-- (soft delete au travers d'une vue, WITH CHECK OPTION) et droits.
-- À lancer sur la base remplie par 02_data.sql. Tout est annulé à la fin.
--   docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_05_vues.sql
-- ===========================================================================
\set QUIET on
\pset tuples_only on
BEGIN;

CREATE FUNCTION pg_temp.verifie(libelle text, condition boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    RAISE NOTICE '% %', CASE WHEN condition THEN 'OK ' ELSE 'KO ' END, libelle;
END $$;

-- Exécute une requête sous un rôle donné ; doit_reussir dit si elle doit
-- passer, attendu est un extrait du message d'erreur espéré sinon.
CREATE FUNCTION pg_temp.essai(libelle text, role_test text, requete text,
                              doit_reussir boolean, attendu text DEFAULT '') RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('SET ROLE %I', role_test);
    BEGIN
        EXECUTE requete;
        RESET ROLE;
        RAISE NOTICE '%  % [%]', CASE WHEN doit_reussir THEN 'OK ' ELSE 'KO ' END, libelle, role_test;
    EXCEPTION WHEN OTHERS THEN
        RESET ROLE;
        RAISE NOTICE '%  % [%] -> %',
            CASE WHEN NOT doit_reussir AND SQLERRM ILIKE '%' || attendu || '%' THEN 'OK ' ELSE 'KO ' END,
            libelle, role_test, SQLERRM;
    END;
END $$;

-- Un message actif qui servira de cobaye
CREATE TEMP TABLE cible AS
SELECT min(id_message) AS id_message FROM messagerie.message WHERE deleted_at IS NULL;
GRANT SELECT ON cible TO PUBLIC;

DO $$
DECLARE
    v_msg int := (SELECT id_message FROM cible);
BEGIN
    RAISE NOTICE '=== vues présentes ===';
    PERFORM pg_temp.verifie('25 vues v_<table>_actif + 3 vues métier',
        (SELECT count(*) FROM pg_views
          WHERE schemaname IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie')) = 28);

    RAISE NOTICE '=== v_produit_complet ===';
    PERFORM pg_temp.verifie('une ligne par produit non supprimé',
        (SELECT count(*) FROM catalogue.v_produit_complet)
        = (SELECT count(*) FROM catalogue.produit WHERE deleted_at IS NULL));
    PERFORM pg_temp.verifie('produits physiques : poids renseigné, chaîne « Poids : ... »',
        NOT EXISTS (SELECT 1 FROM catalogue.v_produit_complet
                     WHERE type_produit = 'physique'
                       AND (poids_kg IS NULL OR caracteristiques NOT LIKE 'Poids : %' OR type_ressource IS NOT NULL)));
    PERFORM pg_temp.verifie('prestations : durée renseignée, chaîne « Type : ... »',
        NOT EXISTS (SELECT 1 FROM catalogue.v_produit_complet
                     WHERE type_produit = 'immateriel'
                       AND (duree_intervention_minutes IS NULL OR caracteristiques NOT LIKE 'Type : %' OR poids_kg IS NOT NULL)));
    PERFORM pg_temp.verifie('chaque produit a au moins une catégorie',
        NOT EXISTS (SELECT 1 FROM catalogue.v_produit_complet WHERE categories IS NULL));

    RAISE NOTICE '=== v_tournee_semaine_prochaine ===';
    PERFORM pg_temp.verifie('toutes les dates sont dans la semaine prochaine (lundi -> dimanche)',
        NOT EXISTS (SELECT 1 FROM livraison.v_tournee_semaine_prochaine
                     WHERE date_tournee <  date_trunc('week', current_date)::date + 7
                        OR date_tournee >= date_trunc('week', current_date)::date + 14));
    PERFORM pg_temp.verifie('total des commandes = livraison_commande des mêmes tournées',
        (SELECT sum(nb_commandes) FROM livraison.v_tournee_semaine_prochaine)
        = (SELECT count(*) FROM livraison.livraison_commande lc
             JOIN livraison.livraison l USING (id_livraison)
             JOIN livraison.tournee t USING (id_tournee)
            WHERE t.date_tournee BETWEEN date_trunc('week', current_date)::date + 7
                                     AND date_trunc('week', current_date)::date + 13));
    PERFORM pg_temp.verifie('nb_commandes_tournee = somme des livraisons de la tournée',
        NOT EXISTS (SELECT 1 FROM livraison.v_tournee_semaine_prochaine v
                     GROUP BY v.id_tournee
                    HAVING max(v.nb_commandes_tournee) <> sum(v.nb_commandes)));

    RAISE NOTICE '=== v_portefeuille_commercial ===';
    PERFORM pg_temp.verifie('commercial 21 : autant de lignes que de fournisseurs suivis',
        (SELECT count(*) FROM comptes.v_portefeuille_commercial WHERE id_commercial = 21)
        = (SELECT count(*) FROM comptes.vendeur WHERE id_commercial = 21 AND deleted_at IS NULL));

    RAISE NOTICE '=== vues v_<table>_actif et soft delete ===';
    PERFORM pg_temp.verifie('v_message_actif ne montre pas les messages supprimés',
        (SELECT count(*) FROM messagerie.v_message_actif)
        = (SELECT count(*) FROM messagerie.message WHERE deleted_at IS NULL)
        AND (SELECT count(*) FROM messagerie.message WHERE deleted_at IS NOT NULL) > 0);
END $$;

-- DELETE au travers de la vue (admin) : devient un soft delete
SELECT pg_temp.essai('DELETE d''un message par la vue', 'r_admin',
    'DELETE FROM messagerie.v_message_actif WHERE id_message = (SELECT id_message FROM pg_temp.cible)', true);
SELECT pg_temp.verifie('le message a disparu de la vue mais reste dans la table (deleted_at)',
    NOT EXISTS (SELECT 1 FROM messagerie.v_message_actif WHERE id_message = (SELECT id_message FROM cible))
    AND EXISTS (SELECT 1 FROM messagerie.message
                 WHERE id_message = (SELECT id_message FROM cible) AND deleted_at IS NOT NULL));
DO $$
DECLARE
    v_msg int := (SELECT id_message FROM cible);
BEGIN
    CALL outils.restaurer('messagerie.message', v_msg);
END $$;
SELECT pg_temp.verifie('après outils.restaurer, le message réapparaît dans la vue',
    EXISTS (SELECT 1 FROM messagerie.v_message_actif WHERE id_message = (SELECT id_message FROM cible)));

-- WITH CHECK OPTION : on ne « cache » pas une ligne en modifiant deleted_at par la vue
SELECT pg_temp.essai('UPDATE deleted_at par la vue (CHECK OPTION)', 'r_admin',
    'UPDATE messagerie.v_message_actif SET deleted_at = now() WHERE id_message = (SELECT id_message FROM pg_temp.cible)',
    false, 'check option');

-- Écriture par une vue v_<table>_actif avec les droits de l'appelant
SELECT pg_temp.essai('INSERT d''une adresse par la vue', 'api_gpa',
    $q$INSERT INTO comptes.v_adresse_actif (id_utilisateur, adresse, code_postal, ville, departement)
       VALUES (12721, '1 rue du Test', '49000', 'Angers', '49')$q$, true);
SELECT pg_temp.verifie('l''adresse insérée par la vue est bien dans la table',
    EXISTS (SELECT 1 FROM comptes.adresse WHERE id_utilisateur = 12721 AND adresse = '1 rue du Test'));

-- Droits
SELECT pg_temp.essai('DELETE par la vue sans droit DELETE', 'api_gpa',
    'DELETE FROM messagerie.v_message_actif WHERE id_message = (SELECT id_message FROM pg_temp.cible)',
    false, 'permission denied');
SELECT pg_temp.essai('lire le catalogue complet', 'r_b2c',
    'SELECT count(*) FROM catalogue.v_produit_complet', true);
SELECT pg_temp.essai('... alors que les entrepôts lui sont fermés', 'r_b2c',
    'SELECT count(*) FROM stock.entrepot', false, 'permission denied');
SELECT pg_temp.essai('lire les tournées de la semaine prochaine', 'r_b2c',
    'SELECT count(*) FROM livraison.v_tournee_semaine_prochaine', false, 'permission denied');
SELECT pg_temp.essai('lire les tournées de la semaine prochaine', 'r_livraison',
    'SELECT count(*) FROM livraison.v_tournee_semaine_prochaine', true);
SELECT pg_temp.essai('écrire dans une vue métier (jointures + agrégats)', 'r_livraison',
    $q$INSERT INTO livraison.v_tournee_semaine_prochaine (date_tournee, zone) VALUES (current_date + 7, 'Test')$q$,
    false, 'cannot insert into view');
SELECT pg_temp.verifie('aucun groupe n''a INSERT / UPDATE / DELETE sur les 3 vues métier',
    NOT EXISTS (SELECT 1
                  FROM unnest(ARRAY['catalogue.v_produit_complet', 'livraison.v_tournee_semaine_prochaine',
                                    'comptes.v_portefeuille_commercial']) AS v
                 CROSS JOIN unnest(ARRAY['r_b2c', 'r_b2b', 'r_livraison', 'r_admin']) AS r
                 CROSS JOIN unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) AS d
                 WHERE has_table_privilege(r, v, d)));
SELECT pg_temp.essai('lire le portefeuille d''un commercial', 'r_b2b',
    'SELECT count(*) FROM comptes.v_portefeuille_commercial WHERE id_commercial = 21', true);
SELECT pg_temp.essai('lire la messagerie par sa vue', 'r_b2c',
    'SELECT count(*) FROM messagerie.v_message_actif', false, 'permission denied');
SELECT pg_temp.essai('lire les vendeurs par leur vue (aucun droit sur vendeur)', 'r_livraison',
    'SELECT count(*) FROM comptes.v_vendeur_actif', false, 'permission denied');

ROLLBACK;
