-- ===========================================================================
-- Preuve de l'utilité des index (étape 7) : EXPLAIN ANALYZE avant / après.
-- À lancer sur la base remplie par 02_data.sql.
--   docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_04_index.sql
--
-- Déroulé, dans une transaction annulée à la fin (la base n'est pas modifiée) :
--   1. chaque requête est exécutée avec les index (EXPLAIN ANALYZE, 3 fois,
--      on garde le meilleur temps pour ne pas mesurer un cache froid) ;
--   2. on supprime tous les index ix_... créés à la section 9 de 01_create.sql ;
--   3. on refait les mêmes mesures sans eux ;
--   4. on affiche le comparatif, puis ROLLBACK : les index reviennent.
-- EXPLAIN ANALYZE exécute vraiment la requête (y compris l'INSERT du cas 12,
-- avec ses triggers) et renvoie le plan choisi et le temps réel.
-- ===========================================================================
\set QUIET on
BEGIN;

CREATE TEMP TABLE mesure (num int, cas text, phase text, ms numeric, index_utilises text);

-- Exécute une requête 3 fois sous EXPLAIN ANALYZE et note le meilleur temps
-- et les index utilisés (clé « Index Name » du plan au format JSON)
-- (p_index_triggers : index utilisés à l'intérieur des triggers, que le plan
--  de la requête elle-même ne montre pas)
CREATE FUNCTION pg_temp.mesurer(p_num int, p_cas text, p_phase text, p_requete text,
                                p_index_triggers text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_json  json;
    v_plan  jsonb;
    v_ms    numeric;
    v_min   numeric;
    v_index text;
BEGIN
    FOR i IN 1 .. 3 LOOP
        EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || p_requete INTO v_json;
        v_plan := v_json::jsonb;
        v_ms   := (v_plan -> 0 ->> 'Execution Time')::numeric;
        v_min  := least(coalesce(v_min, v_ms), v_ms);
    END LOOP;
    SELECT string_agg(DISTINCT n #>> '{}', ', ')
      INTO v_index
      FROM jsonb_path_query(v_plan, 'lax $.**."Index Name"') AS n;
    INSERT INTO mesure VALUES (p_num, p_cas, p_phase, round(v_min, 2),
        coalesce(CASE WHEN p_phase = 'avec' THEN p_index_triggers END, v_index, 'aucun : lecture complète (Seq Scan)'));
END $$;

-- Valeurs cibles choisies dans les données (un client qui a beaucoup
-- commandé, un commercial qui reçoit beaucoup de messages...)
CREATE TEMP TABLE cible AS
SELECT
    21 AS commercial,
    (SELECT id_commande FROM ventes.ligne_commande GROUP BY id_commande HAVING count(*) = 3 ORDER BY id_commande LIMIT 1) AS commande,
    (SELECT id_utilisateur FROM ventes.commande GROUP BY id_utilisateur ORDER BY count(*) DESC, id_utilisateur LIMIT 1) AS client,
    (SELECT id_destinataire FROM messagerie.message GROUP BY id_destinataire ORDER BY count(*) DESC, id_destinataire LIMIT 1) AS destinataire,
    721 AS livreur,
    (SELECT min(id_commande) FROM livraison.livraison_commande) AS commande_livree,
    (SELECT id_categorie FROM catalogue.categorie WHERE nom = 'Cuisine') AS categorie,
    (SELECT id_produit FROM catalogue.commentaire GROUP BY id_produit ORDER BY count(*) DESC, id_produit LIMIT 1) AS produit_avis,
    (SELECT min(id_commande) FROM ventes.commande WHERE statut = 'en_attente') AS commande_en_attente,
    (SELECT min(s.id_produit) FROM stock.stock s JOIN catalogue.produit p USING (id_produit)
      WHERE p.statut = 'actif' AND p.deleted_at IS NULL AND s.quantite_physique - s.quantite_reservee >= 10) AS produit_en_stock;

-- Les 13 requêtes mesurées
CREATE FUNCTION pg_temp.toutes_les_mesures(p_phase text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    c record;
BEGIN
    SELECT * INTO c FROM cible;

    PERFORM pg_temp.mesurer(1, 'Requête 1 : fournisseurs d''un commercial', p_phase, format(
        'SELECT * FROM comptes.vendeur WHERE id_commercial = %s AND deleted_at IS NULL', c.commercial));

    PERFORM pg_temp.mesurer(2, 'Requête 2 : tournées de la semaine prochaine', p_phase,
        $q$SELECT t.date_tournee, t.zone, l.id_livraison, count(lc.id_commande)
             FROM livraison.tournee t
             LEFT JOIN livraison.livraison l ON l.id_tournee = t.id_tournee
             LEFT JOIN livraison.livraison_commande lc ON lc.id_livraison = l.id_livraison
            WHERE t.date_tournee BETWEEN date_trunc('week', current_date + 7)::date
                                     AND date_trunc('week', current_date + 7)::date + 6
            GROUP BY t.date_tournee, t.zone, l.id_livraison
            ORDER BY t.date_tournee, t.zone$q$);

    PERFORM pg_temp.mesurer(3, 'Requête 3 : messages des 7 derniers jours', p_phase,
        $q$SELECT count(*), count(date_lecture) FROM messagerie.message
            WHERE date_envoi >= now() - interval '7 days'$q$);

    PERFORM pg_temp.mesurer(4, 'Recherche : nom contient « cocotte », 20 à 60 €', p_phase,
        $q$SELECT id_produit, nom, prix_ttc FROM catalogue.produit
            WHERE nom ILIKE '%cocotte%' AND prix_ttc BETWEEN 20 AND 60
              AND statut = 'actif' AND deleted_at IS NULL$q$);

    PERFORM pg_temp.mesurer(5, 'Produits d''une catégorie', p_phase, format(
        'SELECT p.id_produit, p.nom FROM catalogue.produit_categorie pc
           JOIN catalogue.produit p USING (id_produit) WHERE pc.id_categorie = %s', c.categorie));

    PERFORM pg_temp.mesurer(6, 'Lignes d''une commande', p_phase, format(
        'SELECT * FROM ventes.ligne_commande WHERE id_commande = %s', c.commande));

    PERFORM pg_temp.mesurer(7, 'Historique des commandes d''un client', p_phase, format(
        'SELECT * FROM ventes.commande WHERE id_utilisateur = %s ORDER BY date_commande DESC', c.client));

    PERFORM pg_temp.mesurer(8, 'Boîte de réception : 20 derniers messages', p_phase, format(
        'SELECT * FROM messagerie.message WHERE id_destinataire = %s ORDER BY date_envoi DESC LIMIT 20', c.destinataire));

    PERFORM pg_temp.mesurer(9, 'Nombre de messages non lus', p_phase, format(
        'SELECT count(*) FROM messagerie.message
          WHERE id_destinataire = %s AND date_lecture IS NULL AND deleted_at IS NULL', c.destinataire));

    PERFORM pg_temp.mesurer(10, 'Tournées d''un livreur', p_phase, format(
        'SELECT t.* FROM livraison.tournee_livreur tl JOIN livraison.tournee t USING (id_tournee)
          WHERE tl.id_livreur = %s ORDER BY t.date_tournee DESC', c.livreur));

    PERFORM pg_temp.mesurer(11, 'Suivi de livraison d''une commande', p_phase, format(
        'SELECT l.* FROM livraison.livraison_commande lc JOIN livraison.livraison l USING (id_livraison)
          WHERE lc.id_commande = %s', c.commande_livree));

    PERFORM pg_temp.mesurer(12, 'Avis d''un produit, du plus récent au plus ancien', p_phase, format(
        'SELECT * FROM catalogue.commentaire WHERE id_produit = %s ORDER BY date_commentaire DESC', c.produit_avis));

    -- Les index servent aussi aux triggers : chaque ligne ajoutée cherche le
    -- stock du produit (stock.id_produit) et recalcule le total de la
    -- commande (ligne_commande.id_commande).
    PERFORM pg_temp.mesurer(13, 'Ajout d''une ligne de commande (triggers)', p_phase, format(
        'INSERT INTO ventes.ligne_commande (id_commande, id_produit, quantite) VALUES (%s, %s, 1)',
        c.commande_en_attente, c.produit_en_stock),
        'dans les triggers : ix_stock_produit, ix_ligne_commande_commande');
END $$;

-- 1. Avec les index
DO $$ BEGIN PERFORM pg_temp.toutes_les_mesures('avec'); END $$;

-- 2. Suppression de tous les index de la section 9 (annulée par le ROLLBACK)
DO $$
DECLARE
    i record;
BEGIN
    FOR i IN SELECT schemaname, indexname FROM pg_indexes
              WHERE indexname LIKE 'ix\_%'
                AND schemaname IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie')
    LOOP
        EXECUTE format('DROP INDEX %I.%I', i.schemaname, i.indexname);
    END LOOP;
END $$;

-- 3. Sans les index
DO $$ BEGIN PERFORM pg_temp.toutes_les_mesures('sans'); END $$;

-- 4. Comparatif
\set QUIET off
SELECT a.num AS "n°",
       a.cas,
       s.ms AS "sans index (ms)",
       a.ms AS "avec index (ms)",
       CASE WHEN a.ms > 0 THEN round(s.ms / a.ms, 1) END AS "gain (x)",
       a.index_utilises AS "index utilisés"
FROM mesure a
JOIN mesure s ON s.num = a.num AND s.phase = 'sans'
WHERE a.phase = 'avec'
ORDER BY a.num;

ROLLBACK;
