-- ===========================================================================
-- TP Marketplace - 03_requetes.sql
-- Requêtes demandées par le sujet :
--   1. Fournisseurs d'un commercial donné
--   2. Tournées de la semaine prochaine + nombre de commandes par livraison
--   3. Rapport sur la messagerie interne sur les 7 derniers jours
--   4. Tous les produits avec toutes leurs caractéristiques
--   5. Scénario de soft delete avec restauration
--   Bonus : rapports d'agrégation et requêtes pivot
--
-- Exécution (le résultat est long, ~40 Mo : la requête 4 liste les ~49 000
-- produits deux fois), depuis PowerShell, résultat dans un fichier :
--   docker compose exec -T db sh -c "psql -U marketplace_admin -d marketplace -a -f /sql/03_requetes.sql 2>&1" | Out-File -Encoding utf8 exports/resultats_requetes.txt
-- -a affiche chaque requête et ses commentaires avant son résultat ;
-- 2>&1 garde aussi les messages NOTICE du scénario de la requête 5.
--
-- Le script n'utilise aucune commande propre à psql : il s'exécute aussi tel
-- quel dans DBeaver. Les paramètres (id du commercial) sont donnés dans un
-- WITH en tête de requête, facile à modifier.
-- Les dates sont relatives au jour d'exécution (current_date, now()), comme
-- les données de 02_data.sql : les résultats ne sont jamais vides.
-- ===========================================================================


-- ===========================================================================
-- REQUÊTE 1 : liste des fournisseurs pour un id commercial donné
-- ---------------------------------------------------------------------------
-- Un fournisseur (boutique, table vendeur) est suivi par 0 ou 1 commercial :
-- la colonne vendeur.id_commercial. On vérifie en plus que l'id donné est
-- bien celui d'un utilisateur ayant le rôle « commercial ».
-- Pour chaque boutique : responsable, contacts, date d'affectation (la
-- demande d'affectation acceptée la plus récente) et nombre de produits en
-- vente. Index utilisé : ix_vendeur_commercial.
-- La même liste existe sous forme de vue : comptes.v_portefeuille_commercial.
-- ===========================================================================
WITH parametre AS (
    SELECT 21 AS id_commercial          -- <-- id du commercial à interroger
)
SELECT v.id_vendeur,
       v.nom_boutique,
       v.statut                               AS statut_boutique,
       f.prenom || ' ' || f.nom               AS responsable,
       v.email_contact,
       v.telephone_contact,
       (SELECT max(d.date_traitement)::date
          FROM comptes.demande_affectation d
         WHERE d.id_vendeur = v.id_vendeur
           AND d.id_commercial = v.id_commercial
           AND d.statut = 'acceptee'
           AND d.deleted_at IS NULL)          AS date_affectation,
       (SELECT count(*)
          FROM catalogue.produit p
         WHERE p.id_vendeur = v.id_vendeur
           AND p.statut = 'actif'
           AND p.deleted_at IS NULL)          AS nb_produits_en_vente
FROM parametre pa
JOIN comptes.vendeur v     ON v.id_commercial = pa.id_commercial
JOIN comptes.utilisateur f ON f.id_utilisateur = v.id_utilisateur
WHERE v.deleted_at IS NULL
  AND EXISTS (SELECT 1                                   -- l'id est bien un commercial
                FROM comptes.utilisateur_role ur
                JOIN comptes.role r ON r.id_role = ur.id_role
               WHERE ur.id_utilisateur = pa.id_commercial
                 AND r.libelle = 'commercial'
                 AND ur.deleted_at IS NULL)
ORDER BY v.nom_boutique;


-- ===========================================================================
-- REQUÊTE 2 : tournées de la semaine prochaine, dans l'ordre chronologique,
--             avec le nombre de commandes gérées par livraison
-- ---------------------------------------------------------------------------
-- « Semaine prochaine » = du lundi au dimanche qui suivent la semaine en
-- cours. date_trunc('week', ...) renvoie le lundi de la semaine en cours ;
-- + 7 donne le lundi suivant, + 14 le lundi d'après (exclu).
-- Le nom du jour vient d'un tableau indexé par isodow (1 = lundi ... 7 =
-- dimanche) : il est en français quelle que soit la langue du serveur.
-- Une livraison peut regrouper plusieurs commandes (table de jonction
-- livraison_commande) : on les compte avec count(...) GROUP BY livraison.
-- LEFT JOIN : une tournée sans livraison apparaît quand même, avec 0.
-- La fonction de fenêtre sum(...) OVER (PARTITION BY tournée) ajoute le total
-- de la tournée sur chaque ligne sans regrouper les lignes.
-- Index utilisés : ix_tournee_date_zone, ix_livraison_tournee,
-- pk_livraison_commande. Même requête en vue : livraison.v_tournee_semaine_prochaine.
-- ===========================================================================
SELECT t.date_tournee,
       (ARRAY['lundi', 'mardi', 'mercredi', 'jeudi', 'vendredi', 'samedi', 'dimanche'])
           [extract(isodow FROM t.date_tournee)::int]          AS jour,
       t.zone,
       t.id_tournee,
       (SELECT string_agg(u.prenom || ' ' || u.nom, ', ' ORDER BY u.nom)
          FROM livraison.tournee_livreur tl
          JOIN comptes.utilisateur u ON u.id_utilisateur = tl.id_livreur
         WHERE tl.id_tournee = t.id_tournee
           AND tl.deleted_at IS NULL)                            AS livreurs,
       l.id_livraison,
       l.numero_suivi,
       count(lc.id_commande)                                     AS nb_commandes,
       sum(count(lc.id_commande)) OVER (PARTITION BY t.id_tournee) AS nb_commandes_tournee
FROM livraison.tournee t
LEFT JOIN livraison.livraison l
       ON l.id_tournee = t.id_tournee AND l.deleted_at IS NULL
LEFT JOIN livraison.livraison_commande lc
       ON lc.id_livraison = l.id_livraison AND lc.deleted_at IS NULL
WHERE t.deleted_at IS NULL
  AND t.date_tournee >= date_trunc('week', current_date)::date + 7
  AND t.date_tournee <  date_trunc('week', current_date)::date + 14
GROUP BY t.id_tournee, l.id_livraison
ORDER BY t.date_tournee, t.zone, l.id_livraison;

-- 2 bis : la même semaine résumée, une ligne par tournée.
SELECT t.date_tournee,
       (ARRAY['lundi', 'mardi', 'mercredi', 'jeudi', 'vendredi', 'samedi', 'dimanche'])
           [extract(isodow FROM t.date_tournee)::int] AS jour,
       t.zone,
       t.statut,
       count(DISTINCT l.id_livraison)          AS nb_livraisons,
       count(lc.id_commande)                   AS nb_commandes,
       round(count(lc.id_commande)::numeric
             / nullif(count(DISTINCT l.id_livraison), 0), 2) AS commandes_par_livraison
FROM livraison.tournee t
LEFT JOIN livraison.livraison l
       ON l.id_tournee = t.id_tournee AND l.deleted_at IS NULL
LEFT JOIN livraison.livraison_commande lc
       ON lc.id_livraison = l.id_livraison AND lc.deleted_at IS NULL
WHERE t.deleted_at IS NULL
  AND t.date_tournee >= date_trunc('week', current_date)::date + 7
  AND t.date_tournee <  date_trunc('week', current_date)::date + 14
GROUP BY t.id_tournee
ORDER BY t.date_tournee, t.zone;


-- ===========================================================================
-- REQUÊTE 3 : rapport sur l'utilisation de la messagerie interne
--             sur les 7 derniers jours
-- ---------------------------------------------------------------------------
-- Période : aujourd'hui et les 6 jours précédents (date_envoi >= current_date - 6).
-- On compte tous les messages envoyés, y compris ceux supprimés depuis
-- (soft delete) : ils ont bien été envoyés. Le nombre de supprimés est
-- donné à part. Index utilisé : ix_message_date_envoi.
-- Le rapport a quatre parties : synthèse, détail par jour, échanges entre
-- rôles (tableau croisé) et utilisateurs les plus actifs.
-- ===========================================================================

-- 3.1 Synthèse de la période
-- count(colonne) ne compte que les valeurs non NULL : count(date_lecture)
-- donne le nombre de messages lus. FILTER (WHERE ...) restreint un agrégat.
SELECT count(*)                                              AS messages_envoyes,
       count(DISTINCT id_expediteur)                         AS expediteurs,
       count(DISTINCT id_destinataire)                       AS destinataires,
       round(count(*) / 7.0, 1)                              AS moyenne_par_jour,
       count(date_lecture)                                   AS lus,
       count(*) - count(date_lecture)                        AS non_lus,
       round(100.0 * count(date_lecture) / nullif(count(*), 0), 1) AS taux_lecture_pct,
       round((extract(epoch FROM avg(date_lecture - date_envoi)) / 3600)::numeric, 1)
                                                             AS delai_moyen_lecture_h,
       count(*) FILTER (WHERE deleted_at IS NOT NULL)        AS supprimes_depuis
FROM messagerie.message
WHERE date_envoi >= current_date - 6;

-- 3.2 Détail jour par jour
-- generate_series produit les 7 dates : un jour sans message apparaît avec 0
-- au lieu de disparaître du rapport.
SELECT j.jour::date                                AS date,
       (ARRAY['lundi', 'mardi', 'mercredi', 'jeudi', 'vendredi', 'samedi', 'dimanche'])
           [extract(isodow FROM j.jour)::int]      AS jour,
       count(m.id_message)                         AS envoyes,
       count(m.date_lecture)                       AS lus,
       count(m.id_message) - count(m.date_lecture) AS non_lus,
       count(DISTINCT m.id_expediteur)             AS expediteurs_actifs
FROM generate_series(current_date - 6, current_date, interval '1 day') AS j(jour)
LEFT JOIN messagerie.message m
       ON m.date_envoi >= j.jour
      AND m.date_envoi <  j.jour + interval '1 day'
GROUP BY j.jour
ORDER BY j.jour;

-- 3.3 Qui écrit à qui ? Tableau croisé rôle de l'expéditeur (lignes) x rôle
-- du destinataire (colonnes) : c'est une requête PIVOT faite avec FILTER.
-- Un utilisateur peut avoir plusieurs rôles (un fournisseur est aussi
-- client) : on retient son rôle principal, le premier dans l'ordre
-- admin > commercial > responsable_logistique > livreur > fournisseur > client.
-- DISTINCT ON garde une seule ligne par utilisateur, la première selon l'ORDER BY.
WITH role_principal AS (
    SELECT DISTINCT ON (ur.id_utilisateur)
           ur.id_utilisateur,
           r.libelle AS role
      FROM comptes.utilisateur_role ur
      JOIN comptes.role r ON r.id_role = ur.id_role
     WHERE ur.deleted_at IS NULL
     ORDER BY ur.id_utilisateur,
              array_position(ARRAY['admin', 'commercial', 'responsable_logistique',
                                   'livreur', 'fournisseur', 'client']::varchar[], r.libelle)
)
SELECT coalesce(re.role, 'TOTAL')                                         AS role_expediteur,
       count(*) FILTER (WHERE rd.role = 'admin')                          AS vers_admin,
       count(*) FILTER (WHERE rd.role = 'commercial')                     AS vers_commercial,
       count(*) FILTER (WHERE rd.role = 'responsable_logistique')         AS vers_resp_logistique,
       count(*) FILTER (WHERE rd.role = 'livreur')                        AS vers_livreur,
       count(*) FILTER (WHERE rd.role = 'fournisseur')                    AS vers_fournisseur,
       count(*) FILTER (WHERE rd.role = 'client')                         AS vers_client,
       count(*)                                                           AS total
FROM messagerie.message m
JOIN role_principal re ON re.id_utilisateur = m.id_expediteur
JOIN role_principal rd ON rd.id_utilisateur = m.id_destinataire
WHERE m.date_envoi >= current_date - 6
GROUP BY ROLLUP (re.role)            -- ROLLUP ajoute une ligne de total
ORDER BY re.role IS NULL, count(*) DESC;

-- 3.4 Les 10 utilisateurs qui ont envoyé le plus de messages
SELECT u.id_utilisateur,
       u.prenom || ' ' || u.nom                      AS utilisateur,
       count(*)                                      AS envoyes,
       count(DISTINCT m.id_destinataire)             AS destinataires_differents,
       count(m.date_lecture)                         AS lus_par_le_destinataire,
       (SELECT count(*)
          FROM messagerie.message r
         WHERE r.id_destinataire = u.id_utilisateur
           AND r.date_envoi >= current_date - 6)     AS recus
FROM messagerie.message m
JOIN comptes.utilisateur u ON u.id_utilisateur = m.id_expediteur
WHERE m.date_envoi >= current_date - 6
GROUP BY u.id_utilisateur
ORDER BY envoyes DESC, u.id_utilisateur
LIMIT 10;


-- ===========================================================================
-- REQUÊTE 4 : liste de tous les produits avec toutes leurs caractéristiques
-- ---------------------------------------------------------------------------
-- Les caractéristiques sont réparties sur trois tables (héritage) :
-- produit (commun), produit_physique (poids, dimensions, couleur, taille...)
-- ou produit_immateriel (durée, mode, nombre d'employés...). La vue
-- catalogue.v_produit_complet (01_create.sql, section 10.1) les réunit par
-- des LEFT JOIN : chaque produit a ses colonnes remplies et celles de l'autre
-- type à NULL. Elle ajoute les catégories, le stock disponible, le prochain
-- créneau, la note moyenne et une colonne « caracteristiques » en texte.
-- Les produits supprimés (soft delete) n'y figurent pas.
-- ===========================================================================

-- 4.1 Version en colonnes
SELECT id_produit, type_produit, nom, nom_boutique, categories, statut,
       prix_ht, taux_tva, prix_ttc,
       -- produits physiques
       reference_sku, poids_kg, longueur_cm, largeur_cm, hauteur_cm,
       couleur, taille, frais_livraison, quantite_disponible,
       -- prestations
       type_ressource, duree_intervention_minutes, mode_prestation,
       nb_employes_necessaires, necessite_reservation, url_ressource, prochain_creneau,
       -- avis
       note_moyenne, nb_avis
FROM catalogue.v_produit_complet
ORDER BY id_produit;

-- 4.2 Version en chaîne de caractères : une ligne lisible par produit
SELECT id_produit,
       nom,
       CASE type_produit WHEN 'physique' THEN 'Produit physique' ELSE 'Prestation' END AS type,
       replace(prix_ttc::text, '.', ',') || ' € TTC'                               AS prix,
       categories,
       caracteristiques
FROM catalogue.v_produit_complet
ORDER BY id_produit;


-- ===========================================================================
-- REQUÊTE 5 : scénario de soft delete avec restauration
-- ---------------------------------------------------------------------------
-- Rappel du mécanisme (01_create.sql, section 8) :
--   - un DELETE est intercepté par le trigger trg_soft_delete, qui pose
--     deleted_at = now() au lieu d'effacer (psql affiche « DELETE 0 ») ;
--   - le trigger trg_soft_delete_cascade propage la date aux tables liées en
--     ON DELETE CASCADE (produit -> produit_physique, produit_categorie) ;
--   - CALL outils.restaurer(table, id) remet deleted_at à NULL, et restaure
--     les enfants supprimés AU MÊME INSTANT que le parent, pas les autres.
--
-- Scénario sur un produit physique en vente, classé dans au moins deux
-- catégories :
--   5.0 état initial ;
--   5.1 le fournisseur l'avait retiré d'une catégorie hier ;
--   5.2 suppression du produit ;
--   5.3 tentative de restaurer seulement le détail physique : refusée ;
--   5.4 restauration du produit.
-- Le tout est dans une transaction annulée à la fin (ROLLBACK) pour que le
-- script puisse être rejoué. Remplacer ROLLBACK par COMMIT pour le garder.
-- ===========================================================================
BEGIN;

-- Le produit choisi pour le scénario (table temporaire, propre à la session)
CREATE TEMP TABLE scenario AS
SELECT p.id_produit,
       (SELECT min(pc.id_categorie)
          FROM catalogue.produit_categorie pc
         WHERE pc.id_produit = p.id_produit) AS id_categorie_retiree_hier
FROM catalogue.produit p
WHERE p.type_produit = 'physique'
  AND p.statut = 'actif'
  AND p.deleted_at IS NULL
  AND (SELECT count(*)
         FROM catalogue.produit_categorie pc
        WHERE pc.id_produit = p.id_produit
          AND pc.deleted_at IS NULL) >= 2
ORDER BY p.id_produit
LIMIT 1;

-- Vue temporaire qui montre l'état du produit et de ses lignes liées.
-- « visible_catalogue » : le produit apparaît-il dans la vue du catalogue ?
CREATE TEMP VIEW etat_scenario AS
SELECT 1 AS ordre, 'catalogue.produit' AS table_source, p.id_produit::text AS cle,
       p.nom AS detail, p.deleted_at,
       EXISTS (SELECT 1 FROM catalogue.v_produit_complet v
                WHERE v.id_produit = p.id_produit) AS visible_catalogue
  FROM catalogue.produit p JOIN scenario s ON s.id_produit = p.id_produit
UNION ALL
SELECT 2, 'catalogue.produit_physique', pp.id_produit::text,
       'SKU ' || pp.reference_sku, pp.deleted_at, NULL
  FROM catalogue.produit_physique pp JOIN scenario s ON s.id_produit = pp.id_produit
UNION ALL
SELECT 3, 'catalogue.produit_categorie', pc.id_produit || ' / ' || pc.id_categorie,
       c.nom, pc.deleted_at, NULL
  FROM catalogue.produit_categorie pc
  JOIN scenario s ON s.id_produit = pc.id_produit
  JOIN catalogue.categorie c ON c.id_categorie = pc.id_categorie
UNION ALL
-- Le stock n'est pas en ON DELETE CASCADE : il n'est pas touché (historique)
SELECT 4, 'stock.stock', st.id_stock::text,
       'entrepôt ' || st.id_entrepot || ', ' || st.quantite_physique || ' unités',
       st.deleted_at, NULL
  FROM stock.stock st JOIN scenario s ON s.id_produit = st.id_produit;

-- 5.0 État initial : tout est actif (deleted_at vide)
SELECT table_source, cle, detail, deleted_at, visible_catalogue
FROM etat_scenario ORDER BY ordre, cle;

-- 5.1 Hier, le fournisseur avait retiré le produit d'une de ses catégories.
-- On simule cette suppression plus ancienne en posant une date d'hier.
UPDATE catalogue.produit_categorie pc
   SET deleted_at = now() - interval '1 day'
  FROM scenario s
 WHERE pc.id_produit = s.id_produit
   AND pc.id_categorie = s.id_categorie_retiree_hier;

-- 5.2 Suppression du produit : un DELETE ordinaire.
-- Le trigger le transforme en soft delete et la cascade suit.
-- (La connexion api_gpa, sans droit DELETE, ferait :
--  CALL outils.supprimer('catalogue.produit', <id>);)
DELETE FROM catalogue.produit
 WHERE id_produit = (SELECT id_produit FROM scenario);

-- Le produit et son détail physique ont la date d'aujourd'hui, les
-- catégories aussi, sauf celle retirée hier qui garde sa date. Le produit
-- n'est plus visible dans le catalogue, mais les lignes existent toujours.
SELECT table_source, cle, detail, deleted_at, visible_catalogue
FROM etat_scenario ORDER BY ordre, cle;

-- 5.3 Restaurer le détail physique seul est refusé : son parent (le produit)
-- est toujours supprimé. Le bloc DO intercepte l'erreur pour l'afficher sans
-- interrompre le scénario (une variable est nécessaire : CALL n'accepte pas
-- de sous-requête en argument).
DO $$
DECLARE
    v_id integer := (SELECT id_produit FROM scenario);
BEGIN
    CALL outils.restaurer('catalogue.produit_physique', v_id);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Restauration refusée comme prévu : %', SQLERRM;
END $$;

-- 5.4 Restauration du produit : la procédure remet deleted_at à NULL ; le
-- trigger de cascade restaure le détail physique et les catégories supprimés
-- en même temps que lui.
DO $$
DECLARE
    v_id integer := (SELECT id_produit FROM scenario);
BEGIN
    CALL outils.restaurer('catalogue.produit', v_id);
END $$;

-- Le produit est de nouveau visible ; la catégorie retirée hier reste
-- retirée, car elle avait été supprimée avant, pour une autre raison.
SELECT table_source, cle, detail, deleted_at, visible_catalogue
FROM etat_scenario ORDER BY ordre, cle;

ROLLBACK;


-- ===========================================================================
-- BONUS : rapports d'agrégation et requêtes pivot
-- ---------------------------------------------------------------------------
-- Une requête « pivot » transforme des valeurs de lignes en colonnes. En
-- PostgreSQL, la façon la plus simple est un agrégat par colonne avec
-- FILTER (WHERE ...). (L'extension tablefunc propose aussi crosstab(), plus
-- lourde à écrire et inutile ici : les colonnes sont connues d'avance.)
-- Le chiffre d'affaires (CA) compte les commandes payées, en préparation,
-- expédiées ou livrées (ni en attente de paiement, ni annulées).
-- ===========================================================================

-- B1. CA TTC mensuel des 12 derniers mois, produits physiques / prestations
-- en colonnes, avec une ligne de total (ROLLUP).
SELECT coalesce(to_char(date_trunc('month', c.date_commande), 'YYYY-MM'), 'TOTAL') AS mois,
       count(DISTINCT c.id_commande)                                          AS nb_commandes,
       sum(l.montant_ligne_ttc) FILTER (WHERE p.type_produit = 'physique')    AS ca_produits_physiques,
       sum(l.montant_ligne_ttc) FILTER (WHERE p.type_produit = 'immateriel')  AS ca_prestations,
       sum(l.montant_ligne_ttc)                                               AS ca_total_ttc,
       round(sum(l.montant_ligne_ttc) / count(DISTINCT c.id_commande), 2)     AS panier_moyen
FROM ventes.commande c
JOIN ventes.ligne_commande l ON l.id_commande = c.id_commande
JOIN catalogue.produit p     ON p.id_produit = l.id_produit   -- même un produit supprimé depuis : c'est de l'historique
WHERE c.deleted_at IS NULL
  AND l.deleted_at IS NULL
  AND c.statut IN ('payee', 'en_preparation', 'expediee', 'livree')
  AND c.date_commande >= date_trunc('month', current_date) - interval '11 months'
GROUP BY ROLLUP (date_trunc('month', c.date_commande))
ORDER BY date_trunc('month', c.date_commande) NULLS LAST;

-- B2. Top 10 des boutiques par CA sur 12 mois glissants.
-- rank() numérote selon le CA ; sum(...) OVER () est le total de toutes les
-- boutiques (calculé avant le LIMIT), pour la part de marché.
WITH ca_boutique AS (
    SELECT p.id_vendeur,
           count(DISTINCT c.id_commande) AS nb_commandes,
           sum(l.montant_ligne_ttc)      AS ca_ttc
      FROM ventes.commande c
      JOIN ventes.ligne_commande l ON l.id_commande = c.id_commande
      JOIN catalogue.produit p     ON p.id_produit = l.id_produit
     WHERE c.deleted_at IS NULL
       AND l.deleted_at IS NULL
       AND c.statut IN ('payee', 'en_preparation', 'expediee', 'livree')
       AND c.date_commande >= now() - interval '12 months'
     GROUP BY p.id_vendeur
)
SELECT rank() OVER (ORDER BY cb.ca_ttc DESC)                       AS rang,
       v.nom_boutique,
       cb.nb_commandes,
       cb.ca_ttc,
       round(100 * cb.ca_ttc / sum(cb.ca_ttc) OVER (), 2)          AS part_du_ca_pct,
       (SELECT round(avg(co.note), 1)
          FROM catalogue.commentaire co
          JOIN catalogue.produit p ON p.id_produit = co.id_produit
         WHERE p.id_vendeur = v.id_vendeur
           AND co.statut_moderation = 'publie'
           AND co.deleted_at IS NULL)                              AS note_moyenne
FROM ca_boutique cb
JOIN comptes.vendeur v ON v.id_vendeur = cb.id_vendeur
ORDER BY rang
LIMIT 10;

-- B3. Pivot : commandes des 12 derniers mois par département de livraison
-- (les 10 plus actifs) et par statut en colonnes.
SELECT a.departement,
       count(*)                                           AS total,
       count(*) FILTER (WHERE c.statut = 'en_attente')    AS en_attente,
       count(*) FILTER (WHERE c.statut = 'payee')         AS payee,
       count(*) FILTER (WHERE c.statut = 'en_preparation') AS en_preparation,
       count(*) FILTER (WHERE c.statut = 'expediee')      AS expediee,
       count(*) FILTER (WHERE c.statut = 'livree')        AS livree,
       count(*) FILTER (WHERE c.statut = 'annulee')       AS annulee,
       round(100.0 * count(*) FILTER (WHERE c.statut = 'annulee') / count(*), 1) AS taux_annulation_pct
FROM ventes.commande c
JOIN comptes.adresse a ON a.id_adresse = c.id_adresse
WHERE c.deleted_at IS NULL
  AND c.date_commande >= now() - interval '12 months'
GROUP BY a.departement
ORDER BY total DESC
LIMIT 10;

-- B4. Pivot : taux de remplissage des créneaux par type de prestation (lignes)
-- et mode de prestation (colonnes), avec une ligne de total.
-- Remplissage = places réservées (hors réservations annulées) / capacité.
-- La sous-requête calcule d'abord les places prises par créneau.
WITH occupation AS (
    SELECT cr.id_creneau,
           cr.capacite,
           pi.type_ressource,
           pi.mode_prestation,
           coalesce(sum(r.nombre_places) FILTER (WHERE r.statut <> 'annulee'), 0) AS places_prises
      FROM stock.creneau cr
      JOIN catalogue.produit_immateriel pi ON pi.id_produit = cr.id_produit
      LEFT JOIN ventes.reservation r
             ON r.id_creneau = cr.id_creneau AND r.deleted_at IS NULL
     WHERE cr.deleted_at IS NULL
       AND cr.statut <> 'annule'
     GROUP BY cr.id_creneau, pi.type_ressource, pi.mode_prestation
)
SELECT coalesce(type_ressource, 'TOTAL')                                     AS type_prestation,
       count(*)                                                              AS nb_creneaux,
       round(100.0 * sum(places_prises) FILTER (WHERE mode_prestation = 'presentiel')
                   / nullif(sum(capacite) FILTER (WHERE mode_prestation = 'presentiel'), 0), 1) AS presentiel_pct,
       round(100.0 * sum(places_prises) FILTER (WHERE mode_prestation = 'distanciel')
                   / nullif(sum(capacite) FILTER (WHERE mode_prestation = 'distanciel'), 0), 1) AS distanciel_pct,
       round(100.0 * sum(places_prises) FILTER (WHERE mode_prestation = 'hybride')
                   / nullif(sum(capacite) FILTER (WHERE mode_prestation = 'hybride'), 0), 1)    AS hybride_pct,
       round(100.0 * sum(places_prises) / sum(capacite), 1)                  AS global_pct
FROM occupation
GROUP BY ROLLUP (type_ressource)
ORDER BY type_ressource NULLS LAST;
