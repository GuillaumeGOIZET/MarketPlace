-- ===========================================================================
-- TP Marketplace - 02_data.sql
-- Alimentation massive (10 000 à 100 000 lignes par table) avec
-- generate_series et random(), dans l'ordre des dépendances.
--
-- Exécution (après 01_create.sql) :
--   docker compose exec db psql -U marketplace_admin -d marketplace -v ON_ERROR_STOP=1 -f /sql/02_data.sql
-- Durée : environ 40 secondes. Le script est rejouable : il vide les
-- tables avant de les remplir.
--
-- ---------------------------------------------------------------------------
-- PRINCIPES
-- ---------------------------------------------------------------------------
-- 1. Tout se fait en INSERT INTO ... SELECT ... FROM generate_series(...) :
--    une seule requête crée des dizaines de milliers de lignes, au lieu de
--    100 000 INSERT écrits à la main.
-- 2. Les dates sont calculées à partir de now() : quel que soit le jour où
--    le script est joué, il y a des commandes récentes, des tournées la
--    semaine prochaine et des messages des 7 derniers jours. Les valeurs
--    tirées au hasard changent donc d'une exécution à l'autre (toujours
--    cohérentes) ; le jeu de données de référence du rendu est l'export
--    INSERT INTO réalisé à la fin du TP.
-- 3. Les triggers « utilisateur » (ceux du fichier 01, pas les clés
--    étrangères) sont désactivés pendant le chargement, puis réactivés.
--    Pourquoi : ce sont des triggers « ligne par ligne » ; sur 85 000 lignes
--    de commande, ils feraient 85 000 recalculs de commande et 85 000
--    recherches de stock, une par une.
--    On calcule à la place, en une requête par table, exactement ce qu'ils
--    auraient fait (montants, stock réservé, créneaux complets...). C'est la
--    pratique habituelle d'un chargement en masse (pg_dump fait de même).
--    Les clés étrangères, CHECK et UNIQUE restent actifs : toute donnée
--    incohérente ferait échouer le script. Des requêtes de contrôle en fin de
--    fichier vérifient que les règles des triggers sont bien respectées.
-- 4. Les identifiants sont donnés explicitement (calculés), ce qui permet de
--    relier les tables par simple calcul. Les compteurs IDENTITY sont recalés
--    à la fin pour que les prochains INSERT de l'application repartent après.
-- 5. Les tables de travail (t_..., ref_...) sont des tables temporaires
--    supprimées automatiquement à la fin de la transaction (ON COMMIT DROP).
--
-- ---------------------------------------------------------------------------
-- PLAGES D'IDENTIFIANTS DES UTILISATEURS (60 000 comptes)
-- ---------------------------------------------------------------------------
--        1 -     20  administrateurs
--       21 -    520  commerciaux (500)
--      521 -    720  responsables logistique (200)
--      721 -  2 720  livreurs (2 000 : 100 par zone de livraison)
--    2 721 - 12 720  fournisseurs (10 000) ; le vendeur n° v appartient à
--                    l'utilisateur 2 720 + v
--                    vendeurs 1 à 7 500 : produits physiques
--                    vendeurs 7 501 à 10 000 : prestations
--   12 721 - 50 000  clients inscrits depuis plus de 2 ans
--   50 001 - 60 000  clients inscrits ces 2 dernières années
--
-- Volumes obtenus : voir le tableau affiché à la fin du script. Seules trois
-- tables de référence restent petites, volontairement : role (6 rôles),
-- mode_paiement (6 moyens de paiement) et categorie (51 rayons). Les gonfler
-- à 10 000 lignes n'aurait aucun sens métier (libellés uniques, listes
-- affichées dans les menus des applications).
-- ===========================================================================

BEGIN;

SET LOCAL work_mem = '64MB';       -- tris et regroupements en mémoire

-- ===========================================================================
-- 0. PRÉPARATION
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 0.1 Remise à zéro des 25 tables (TRUNCATE ne déclenche pas les triggers
--     de soft delete : c'est un vrai vidage, réservé à ce script de
--     chargement). RESTART IDENTITY remet les compteurs à 1.
-- ---------------------------------------------------------------------------
TRUNCATE comptes.role, comptes.utilisateur, comptes.utilisateur_role, comptes.vendeur,
         comptes.adresse, comptes.demande_affectation,
         catalogue.categorie, catalogue.produit, catalogue.produit_physique,
         catalogue.produit_immateriel, catalogue.produit_categorie, catalogue.commentaire,
         stock.entrepot, stock.stock, stock.creneau,
         ventes.mode_paiement, ventes.commande, ventes.ligne_commande, ventes.paiement,
         ventes.reservation,
         livraison.tournee, livraison.tournee_livreur, livraison.livraison,
         livraison.livraison_commande,
         messagerie.message
RESTART IDENTITY CASCADE;

-- ---------------------------------------------------------------------------
-- 0.2 Désactivation des triggers utilisateur (voir principe 3).
--     DISABLE TRIGGER USER garde les clés étrangères (triggers « système »).
--     ALTER TABLE est transactionnel : si le script échoue, le ROLLBACK
--     remet les triggers en service.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    t record;
BEGIN
    FOR t IN SELECT schemaname, tablename FROM pg_tables
              WHERE schemaname IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie')
    LOOP
        EXECUTE format('ALTER TABLE %I.%I DISABLE TRIGGER USER', t.schemaname, t.tablename);
    END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 0.3 Fonctions de tirage au sort (temporaires : schéma pg_temp, elles
--     disparaissent à la fin de la session). VOLATILE : un nouveau tirage à
--     chaque ligne.
-- ---------------------------------------------------------------------------

-- Un élément au hasard dans un tableau : pg_temp.au_hasard(ARRAY['a','b','c'])
CREATE OR REPLACE FUNCTION pg_temp.au_hasard(liste anyarray)
RETURNS anyelement LANGUAGE sql VOLATILE AS
$$ SELECT liste[1 + floor(random() * cardinality(liste))::int] $$;

-- Un entier au hasard entre mini et maxi inclus
CREATE OR REPLACE FUNCTION pg_temp.entre(mini int, maxi int)
RETURNS int LANGUAGE sql VOLATILE AS
$$ SELECT mini + floor(random() * (maxi - mini + 1))::int $$;

-- Un montant au hasard entre mini et maxi (2 décimales)
CREATE OR REPLACE FUNCTION pg_temp.montant_entre(mini numeric, maxi numeric)
RETURNS numeric LANGUAGE sql VOLATILE AS
$$ SELECT round(mini + random()::numeric * (maxi - mini), 2) $$;

-- Tirage pondéré : pg_temp.au_hasard_pondere(ARRAY['oui','non'], ARRAY[90,10])
-- renvoie 'oui' 9 fois sur 10.
CREATE OR REPLACE FUNCTION pg_temp.au_hasard_pondere(valeurs text[], poids int[])
RETURNS text LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    tirage numeric := random() * (SELECT sum(p) FROM unnest(poids) AS p);
    cumul  numeric := 0;
BEGIN
    FOR i IN 1 .. cardinality(valeurs) LOOP
        cumul := cumul + poids[i];
        IF tirage < cumul THEN
            RETURN valeurs[i];
        END IF;
    END LOOP;
    RETURN valeurs[cardinality(valeurs)];
END $$;

-- ---------------------------------------------------------------------------
-- 0.4 Listes de valeurs réalistes (une seule ligne, une colonne par liste)
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE ref_listes ON COMMIT DROP AS
SELECT
    ARRAY['Emma','Louise','Jade','Alice','Chloé','Lina','Léa','Manon','Inès','Camille',
          'Sarah','Zoé','Juliette','Anna','Rose','Léna','Lucie','Clara','Margaux','Nina',
          'Gabriel','Léo','Raphaël','Louis','Arthur','Jules','Hugo','Adam','Lucas','Nathan',
          'Paul','Tom','Noah','Ethan','Théo','Sacha','Maël','Nolan','Mathis','Enzo',
          'Yanis','Karim','Mehdi','Sofia','Aya','Fatima','Thomas','Nicolas','Julien','Antoine',
          'Céline','Sandrine','Isabelle','Nathalie','Pierre','Philippe','Marie','Sophie','Élodie','Kevin'] AS prenoms,
    ARRAY['Martin','Bernard','Thomas','Petit','Robert','Richard','Durand','Dubois','Moreau','Laurent',
          'Simon','Michel','Lefebvre','Leroy','Roux','David','Bertrand','Morel','Fournier','Girard',
          'Bonnet','Dupont','Lambert','Fontaine','Rousseau','Vincent','Muller','Faure','André','Mercier',
          'Blanc','Guérin','Boyer','Garnier','Chevalier','François','Legrand','Gauthier','Garcia','Perrin',
          'Robin','Clément','Morin','Henry','Roussel','Mathieu','Masson','Marchand','Duval','Denis',
          'Dumont','Lemaire','Noël','Meyer','Dufour','Meunier','Le Gall','Le Goff','Nguyen','Da Silva'] AS noms,
    ARRAY['rue de la République','avenue Jean Jaurès','rue Victor Hugo','boulevard Gambetta','rue Pasteur',
          'place de la Mairie','rue des Lilas','allée des Tilleuls','chemin des Vignes','rue du Moulin',
          'avenue de la Gare','rue Nationale','impasse des Roses','rue de l''Église','boulevard Voltaire',
          'rue Émile Zola','rue du Commerce','avenue Foch','rue des Écoles','quai de la Loire'] AS rues,
    ARRAY['Bâtiment B','Appartement 12','Résidence Les Pins','2e étage','Porte gauche','Escalier C'] AS complements,
    ARRAY['Noir','Blanc','Gris','Bleu marine','Rouge','Vert sapin','Beige','Jaune moutarde',
          'Rose poudré','Bordeaux','Kaki','Bleu ciel'] AS couleurs,
    ARRAY['classique','premium','édition limitée','éco-conçu','vintage','compact','pro',
          'essentiel','grand modèle','artisanal','nouvelle collection'] AS qualificatifs,
    ARRAY['Atelier Loire','Breizh Design','Nordika','Solea','Urbania','Kerlann','Maison Vergne',
          'Altitude','Pixelis','Terre & Bois','Lumen','Cap Ouest'] AS marques,
    ARRAY['Garantie 2 ans.','Expédié depuis un entrepôt en France.','Emballage 100 % recyclable.',
          'Retour gratuit sous 30 jours.','Fabrication soignée, contrôlée à la main.'] AS phrases_produit,
    ARRAY['découverte','perfectionnement','intensif','sur mesure','express','premium',
          'en petit groupe','formule complète'] AS niveaux,
    ARRAY['Animé par un professionnel certifié.','Support remis à chaque participant.',
          'Attestation remise en fin de prestation.','Annulation gratuite jusqu''à 48 h avant.',
          'Matériel fourni.'] AS phrases_service,
    ARRAY['Atelier','Maison','Comptoir','Boutique','Studio','La Fabrique','Le Coin','Les Ateliers'] AS boutiques_debut,
    ARRAY['du Val','des Artisans','Loire','Breizh','Provence','Nordique','Urbain','Bio','Vintage',
          'Numérique','des Sports','Créatif','du Savoir','Pro Services','Horizon'] AS boutiques_fin,
    ARRAY['Merci de laisser le colis chez le gardien.','Digicode 4589B.','Livrer après 18 h si possible.',
          'C''est un cadeau, merci de ne pas joindre la facture.','Sonner deux fois.'] AS commentaires_commande,
    ARRAY['Première participation.','Je viendrai avec un collègue.',
          'Merci d''envoyer le lien de connexion la veille.','Accès PMR nécessaire.'] AS commentaires_reservation,
    ARRAY['Parfait, je recommande vivement !','Excellente qualité, rien à redire.','Au-delà de mes attentes.',
          'Très satisfait, je reviendrai.','Rapport qualité-prix imbattable.'] AS avis_5,
    ARRAY['Très bien dans l''ensemble.','Bonne qualité, petit bémol sur le prix.','Conforme à la description.',
          'Satisfait, quelques détails à améliorer.'] AS avis_4,
    ARRAY['Correct, sans plus.','Moyen, je m''attendais à mieux.','Ni bon ni mauvais.',
          'Quelques défauts mais ça fait le travail.'] AS avis_3,
    ARRAY['Déçu par la qualité.','Ne correspond pas vraiment à la description.','Service client peu réactif.'] AS avis_2,
    ARRAY['Très déçu, je ne recommande pas.','Qualité médiocre, demande de remboursement.',
          'Rien ne s''est passé comme prévu.'] AS avis_1,
    ARRAY['Mise à jour du catalogue','Question sur les frais de port','Rupture de stock annoncée',
          'Demande de rendez-vous','Nouveaux produits à mettre en ligne','Campagne promotionnelle de Noël',
          'Bilan des ventes du mois','Retour client à traiter','Négociation de commission',
          'Mise en avant sur la page d''accueil'] AS sujets_commerciaux,
    ARRAY['Bonjour, pouvez-vous me rappeler cette semaine ? Merci.',
          'Je vous envoie la liste des nouveaux articles à valider.',
          'Le stock sera réapprovisionné sous 10 jours.',
          'Les ventes sont en hausse ce mois-ci, bravo !',
          'Pouvons-nous prévoir un point mardi à 10 h ?',
          'Merci pour votre retour, je m''en occupe.'] AS contenus_commerciaux,
    ARRAY['Validation de votre compte vendeur','Rappel des conditions générales',
          'Documents justificatifs manquants','Contrôle qualité des fiches produits',
          'Signalement d''un avis client','Mise à jour de vos coordonnées'] AS sujets_admin,
    ARRAY['Bonjour, merci de compléter votre profil.','Votre compte a bien été validé.',
          'Certaines fiches produits sont incomplètes, merci de les corriger.',
          'Un avis client a été signalé, merci de nous donner votre version.',
          'Nous avons bien reçu vos documents.'] AS contenus_admin,
    ARRAY['Planning de la tournée de demain','Colis endommagé','Client absent','Retard sur la tournée',
          'Point relais fermé','Adresse introuvable','Problème de véhicule','Demande de remplacement'] AS sujets_logistique,
    ARRAY['Je serai en retard d''environ 30 minutes.','Le client était absent, avis de passage déposé.',
          'Le colis est arrivé abîmé, photo jointe.','Pouvez-vous me confirmer l''ordre des arrêts ?',
          'Le point relais est fermé pour congés.','Tournée terminée, tous les colis sont livrés.'] AS contenus_logistique;

-- ---------------------------------------------------------------------------
-- 0.5 Villes de France (vraies villes, codes postaux et départements) et
--     zone de livraison de chaque département. Le poids sert au tirage : une
--     ville de poids 3 sort trois fois plus souvent qu'une ville de poids 1.
--     Les départements d'outre-mer n'ont pas de zone : ils sont livrés par
--     transporteur (livraison sans tournée).
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE ref_ville ON COMMIT DROP AS
SELECT * FROM (VALUES
    ('Paris', '75001', '75', 'Paris', 3), ('Paris', '75011', '75', 'Paris', 3),
    ('Paris', '75015', '75', 'Paris', 3), ('Paris', '75018', '75', 'Paris', 3),
    ('Boulogne-Billancourt', '92100', '92', 'Petite couronne', 2), ('Nanterre', '92000', '92', 'Petite couronne', 1),
    ('Montreuil', '93100', '93', 'Petite couronne', 2), ('Saint-Denis', '93200', '93', 'Petite couronne', 1),
    ('Créteil', '94000', '94', 'Petite couronne', 1), ('Vitry-sur-Seine', '94400', '94', 'Petite couronne', 1),
    ('Versailles', '78000', '78', 'Grande couronne', 1), ('Évry-Courcouronnes', '91000', '91', 'Grande couronne', 1),
    ('Cergy', '95000', '95', 'Grande couronne', 1), ('Meaux', '77100', '77', 'Grande couronne', 1),
    ('Lille', '59000', '59', 'Hauts-de-France', 3), ('Roubaix', '59100', '59', 'Hauts-de-France', 1),
    ('Arras', '62000', '62', 'Hauts-de-France', 1), ('Amiens', '80000', '80', 'Hauts-de-France', 1),
    ('Rouen', '76000', '76', 'Normandie', 2), ('Le Havre', '76600', '76', 'Normandie', 1),
    ('Caen', '14000', '14', 'Normandie', 1),
    ('Rennes', '35000', '35', 'Bretagne', 2), ('Brest', '29200', '29', 'Bretagne', 1),
    ('Lorient', '56100', '56', 'Bretagne', 1), ('Saint-Brieuc', '22000', '22', 'Bretagne', 1),
    ('Nantes', '44000', '44', 'Pays de la Loire', 3), ('Saint-Nazaire', '44600', '44', 'Pays de la Loire', 1),
    ('Angers', '49000', '49', 'Pays de la Loire', 2), ('Cholet', '49300', '49', 'Pays de la Loire', 1),
    ('Le Mans', '72000', '72', 'Pays de la Loire', 1), ('Laval', '53000', '53', 'Pays de la Loire', 1),
    ('La Roche-sur-Yon', '85000', '85', 'Pays de la Loire', 1),
    ('Tours', '37000', '37', 'Centre-Val de Loire', 1), ('Orléans', '45000', '45', 'Centre-Val de Loire', 1),
    ('Bourges', '18000', '18', 'Centre-Val de Loire', 1),
    ('Strasbourg', '67000', '67', 'Grand Est', 2), ('Mulhouse', '68100', '68', 'Grand Est', 1),
    ('Metz', '57000', '57', 'Grand Est', 1), ('Nancy', '54000', '54', 'Grand Est', 1),
    ('Reims', '51100', '51', 'Grand Est', 1),
    ('Dijon', '21000', '21', 'Bourgogne-Franche-Comté', 1), ('Besançon', '25000', '25', 'Bourgogne-Franche-Comté', 1),
    ('Lyon', '69003', '69', 'Lyon et Loire', 3), ('Lyon', '69007', '69', 'Lyon et Loire', 2),
    ('Villeurbanne', '69100', '69', 'Lyon et Loire', 1), ('Saint-Étienne', '42000', '42', 'Lyon et Loire', 1),
    ('Grenoble', '38000', '38', 'Alpes', 2), ('Chambéry', '73000', '73', 'Alpes', 1),
    ('Annecy', '74000', '74', 'Alpes', 1),
    ('Clermont-Ferrand', '63000', '63', 'Auvergne', 1),
    ('Poitiers', '86000', '86', 'Poitou-Limousin', 1), ('Limoges', '87000', '87', 'Poitou-Limousin', 1),
    ('La Rochelle', '17000', '17', 'Poitou-Limousin', 1),
    ('Bordeaux', '33000', '33', 'Gironde et Pays basque', 3), ('Mérignac', '33700', '33', 'Gironde et Pays basque', 1),
    ('Pau', '64000', '64', 'Gironde et Pays basque', 1), ('Bayonne', '64100', '64', 'Gironde et Pays basque', 1),
    ('Toulouse', '31000', '31', 'Toulouse', 3), ('Colomiers', '31770', '31', 'Toulouse', 1),
    ('Montpellier', '34000', '34', 'Languedoc-Roussillon', 2), ('Nîmes', '30000', '30', 'Languedoc-Roussillon', 1),
    ('Perpignan', '66000', '66', 'Languedoc-Roussillon', 1),
    ('Marseille', '13001', '13', 'Provence', 2), ('Marseille', '13008', '13', 'Provence', 2),
    ('Aix-en-Provence', '13100', '13', 'Provence', 1), ('Toulon', '83000', '83', 'Provence', 1),
    ('Avignon', '84000', '84', 'Provence', 1),
    ('Nice', '06000', '06', 'Côte d''Azur', 2), ('Cannes', '06400', '06', 'Côte d''Azur', 1),
    ('Antibes', '06600', '06', 'Côte d''Azur', 1),
    ('Ajaccio', '20000', '2A', 'Corse', 1), ('Bastia', '20200', '2B', 'Corse', 1),
    ('Pointe-à-Pitre', '97110', '971', NULL, 1), ('Fort-de-France', '97200', '972', NULL, 1),
    ('Cayenne', '97300', '973', NULL, 1), ('Saint-Denis', '97400', '974', NULL, 1)
) AS v(ville, code_postal, departement, zone, poids);

-- Une ligne par « billet de tirage » (ville répétée selon son poids), numérotée k
CREATE TEMP TABLE ref_ville_ponderee ON COMMIT DROP AS
SELECT row_number() OVER (ORDER BY v.code_postal, g.n)::int AS k, v.ville, v.code_postal, v.departement, v.zone
FROM ref_ville v
CROSS JOIN LATERAL generate_series(1, v.poids) AS g(n);

-- Même chose sans l'outre-mer (implantation des entrepôts)
CREATE TEMP TABLE ref_ville_metropole ON COMMIT DROP AS
SELECT row_number() OVER (ORDER BY k)::int AS k, ville, code_postal, departement, zone
FROM ref_ville_ponderee
WHERE zone IS NOT NULL;

-- Zone de livraison de chaque département
CREATE TEMP TABLE ref_zone ON COMMIT DROP AS
SELECT DISTINCT departement, zone FROM ref_ville;

-- Les 20 zones de métropole, numérotées (pour répartir les livreurs)
CREATE TEMP TABLE ref_zone_liste ON COMMIT DROP AS
SELECT row_number() OVER (ORDER BY zone)::int AS rang, zone
FROM (SELECT DISTINCT zone FROM ref_ville WHERE zone IS NOT NULL) z;

-- ---------------------------------------------------------------------------
-- 0.6 Rayons du catalogue et « profil » des articles de chaque rayon :
--     articles possibles, fourchette de prix et de poids, TVA, type de
--     taille (vêtement, pointure...). Ils pilotent la génération des produits.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE ref_sous_cat_physique ON COMMIT DROP AS
SELECT c.*,
       row_number() OVER (PARTITION BY c.parent ORDER BY c.nom)::int AS rang   -- rang dans son rayon parent
FROM (VALUES
    ('Mode', 'T-shirts et polos', ARRAY['T-shirt col rond','Polo piqué','T-shirt col V','Débardeur'], 9, 35, 0.15, 0.35, 20, 'vetement', true),
    ('Mode', 'Pulls et sweats', ARRAY['Pull en laine','Sweat à capuche','Gilet zippé','Pull col roulé'], 25, 90, 0.30, 0.80, 20, 'vetement', true),
    ('Mode', 'Pantalons et jeans', ARRAY['Jean slim','Chino','Pantalon de jogging','Short en lin'], 25, 95, 0.30, 0.90, 20, 'vetement', true),
    ('Mode', 'Chaussures', ARRAY['Baskets en toile','Bottines en cuir','Sandales','Chaussures de ville'], 30, 150, 0.60, 1.50, 20, 'pointure', true),
    ('Mode', 'Sacs et accessoires', ARRAY['Sac à dos','Ceinture en cuir','Écharpe','Casquette','Portefeuille'], 10, 120, 0.10, 1.20, 20, 'unique', true),
    ('Maison', 'Décoration', ARRAY['Vase en céramique','Cadre photo','Coussin','Bougie parfumée','Miroir rond'], 8, 80, 0.20, 4.00, 20, NULL, true),
    ('Maison', 'Cuisine', ARRAY['Poêle antiadhésive','Cocotte en fonte','Set de couteaux','Théière','Moulin à poivre'], 12, 150, 0.30, 6.00, 20, NULL, true),
    ('Maison', 'Linge de maison', ARRAY['Housse de couette','Plaid','Serviette de bain','Nappe en lin'], 15, 90, 0.40, 2.50, 20, NULL, true),
    ('Maison', 'Luminaires', ARRAY['Lampe de chevet','Suspension en rotin','Guirlande lumineuse','Lampadaire'], 15, 180, 0.30, 8.00, 20, NULL, false),
    ('Maison', 'Mobilier', ARRAY['Table basse','Étagère murale','Chaise scandinave','Tabouret de bar'], 40, 450, 3.00, 35.00, 20, NULL, true),
    ('High-tech', 'Smartphones et tablettes', ARRAY['Smartphone reconditionné','Tablette 10 pouces','Coque de protection','Chargeur rapide'], 9, 600, 0.05, 0.60, 20, NULL, true),
    ('High-tech', 'Informatique', ARRAY['Clavier mécanique','Souris sans fil','Écran 27 pouces','Disque SSD 1 To','Hub USB-C'], 15, 400, 0.10, 7.00, 20, NULL, false),
    ('High-tech', 'Audio', ARRAY['Casque Bluetooth','Enceinte portable','Écouteurs sans fil','Barre de son'], 20, 300, 0.05, 4.00, 20, NULL, true),
    ('High-tech', 'Photo et vidéo', ARRAY['Appareil photo hybride','Trépied','Carte mémoire 128 Go','Caméra de sport'], 10, 900, 0.02, 1.50, 20, NULL, false),
    ('High-tech', 'Objets connectés', ARRAY['Montre connectée','Ampoule connectée','Thermostat intelligent','Caméra de surveillance'], 15, 250, 0.05, 0.60, 20, NULL, false),
    ('Sport et loisirs', 'Fitness', ARRAY['Tapis de yoga','Haltères 5 kg','Corde à sauter','Élastiques de musculation'], 8, 90, 0.20, 10.00, 20, NULL, true),
    ('Sport et loisirs', 'Vélo', ARRAY['Casque de vélo','Antivol en U','Éclairage LED','Sacoche de porte-bagages'], 10, 120, 0.20, 2.00, 20, NULL, true),
    ('Sport et loisirs', 'Randonnée', ARRAY['Sac de randonnée 30 L','Gourde isotherme','Bâtons de marche','Lampe frontale'], 10, 150, 0.10, 1.50, 20, NULL, true),
    ('Sport et loisirs', 'Jeux et jouets', ARRAY['Jeu de société','Puzzle 1000 pièces','Peluche','Jeu de construction'], 8, 70, 0.20, 2.00, 20, NULL, false),
    ('Culture', 'Livres', ARRAY['Roman','Livre de cuisine','Guide de voyage','Essai'], 7, 35, 0.20, 1.20, 5.5, NULL, false),
    ('Culture', 'Bandes dessinées', ARRAY['Album de BD','Manga','Roman graphique'], 7, 25, 0.20, 0.60, 5.5, NULL, false),
    ('Culture', 'Papeterie', ARRAY['Carnet ligné','Agenda 2027','Stylo plume','Set de crayons'], 3, 40, 0.05, 0.50, 20, NULL, true),
    ('Jardin et bricolage', 'Outillage', ARRAY['Perceuse visseuse','Coffret d''embouts','Niveau laser','Scie sauteuse'], 15, 250, 0.30, 4.00, 20, NULL, false),
    ('Jardin et bricolage', 'Jardinage', ARRAY['Sécateur','Arrosoir 10 L','Gants de jardinage','Tuyau d''arrosage 25 m'], 5, 80, 0.10, 4.00, 20, NULL, true),
    ('Jardin et bricolage', 'Plantes et graines', ARRAY['Plante d''intérieur','Kit de graines potagères','Terreau bio 20 L','Bulbes de tulipes'], 3, 45, 0.05, 20.00, 10, NULL, false)
) AS c(parent, nom, articles, prix_min, prix_max, poids_min, poids_max, taux_tva, gamme_taille, avec_couleur);

-- Rayons de prestations : type de ressource, durées possibles (minutes),
-- personnel nécessaire, capacité d'un créneau, modes possibles, TVA
-- (0 % : formation professionnelle exonérée ; 10 % : services à la personne).
CREATE TEMP TABLE ref_sous_cat_service ON COMMIT DROP AS
SELECT c.*,
       row_number() OVER (PARTITION BY c.parent ORDER BY c.nom)::int AS rang
FROM (VALUES
    ('Formations', 'Formations numériques', ARRAY['Formation Excel avancé','Initiation à Python','Créer son site WordPress','Formation SQL et bases de données','Les bases de la cybersécurité'],
        'formation', 150, 1200, ARRAY[420, 840, 1260], 2, 6, 15, ARRAY['presentiel','distanciel','hybride'], 0),
    ('Formations', 'Management et efficacité', ARRAY['Prendre la parole en public','Gestion du temps','Manager une équipe','Conduite de réunion'],
        'formation', 200, 900, ARRAY[210, 420, 840], 2, 6, 12, ARRAY['presentiel','distanciel','hybride'], 0),
    ('Formations', 'Langues', ARRAY['Anglais professionnel','Espagnol débutant','Italien conversation','Français langue étrangère'],
        'cours', 20, 60, ARRAY[60, 90], 1, 1, 6, ARRAY['presentiel','distanciel'], 20),
    ('Cours et ateliers', 'Soutien scolaire', ARRAY['Soutien en mathématiques','Aide aux devoirs','Préparation au bac de français','Cours de physique-chimie'],
        'cours', 20, 45, ARRAY[60, 90, 120], 1, 1, 3, ARRAY['presentiel','distanciel'], 20),
    ('Cours et ateliers', 'Cours de musique', ARRAY['Cours de guitare','Cours de piano','Cours de chant','Éveil musical'],
        'cours', 25, 50, ARRAY[30, 45, 60], 1, 1, 4, ARRAY['presentiel','distanciel'], 20),
    ('Cours et ateliers', 'Ateliers créatifs', ARRAY['Atelier poterie','Atelier cuisine du monde','Atelier couture','Atelier œnologie','Atelier photo'],
        'atelier', 30, 90, ARRAY[120, 180], 2, 6, 12, ARRAY['presentiel'], 20),
    ('Cours et ateliers', 'Coaching sportif', ARRAY['Séance de coaching','Cours de yoga','Pilates en petit groupe','Remise en forme'],
        'cours', 25, 70, ARRAY[45, 60], 1, 1, 8, ARRAY['presentiel','distanciel'], 20),
    ('Services à domicile', 'Installation et montage', ARRAY['Montage de meuble','Installation de luminaire','Pose d''étagères','Installation d''électroménager'],
        'intervention', 40, 150, ARRAY[60, 120, 180], 2, 1, 1, ARRAY['presentiel'], 20),
    ('Services à domicile', 'Dépannage informatique', ARRAY['Dépannage PC à domicile','Installation box et Wi-Fi','Récupération de données','Configuration de smartphone'],
        'intervention', 40, 120, ARRAY[60, 90], 1, 1, 1, ARRAY['presentiel','distanciel'], 20),
    ('Services à domicile', 'Entretien de la maison', ARRAY['Ménage à domicile','Nettoyage de vitres','Entretien de jardin','Taille de haies'],
        'intervention', 25, 200, ARRAY[120, 180, 240], 3, 1, 1, ARRAY['presentiel'], 10),
    ('Conseil', 'Conseil aux particuliers', ARRAY['Conseil en décoration','Bilan énergétique du logement','Conseil en rangement','Coaching budget'],
        'conseil', 60, 400, ARRAY[60, 120, 180], 2, 1, 2, ARRAY['presentiel','distanciel','hybride'], 20),
    ('Conseil', 'Conseil aux professionnels', ARRAY['Audit SEO','Conseil en stratégie digitale','Audit de cybersécurité','Accompagnement à la création d''entreprise'],
        'conseil', 300, 2500, ARRAY[120, 240, 420], 4, 1, 3, ARRAY['presentiel','distanciel','hybride'], 20)
) AS c(parent, nom, intitules, type_ressource, prix_min, prix_max, durees, employes_max, capacite_min, capacite_max, modes, taux_tva);

-- Rayons parents : numérotés par type, avec leur nombre de sous-rayons.
-- La spécialité d'un vendeur v est le rayon de rang (v modulo nb) + 1.
CREATE TEMP TABLE ref_parent ON COMMIT DROP AS
SELECT x.type_produit, x.parent AS nom, x.nb_sous::int,
       row_number() OVER (PARTITION BY x.type_produit ORDER BY x.parent)::int AS rang,
       count(*) OVER (PARTITION BY x.type_produit)::int AS nb
FROM (SELECT 'physique' AS type_produit, parent, count(*) AS nb_sous FROM ref_sous_cat_physique GROUP BY parent
      UNION ALL
      SELECT 'immateriel', parent, count(*) FROM ref_sous_cat_service GROUP BY parent) x;


-- ===========================================================================
-- 1. RÉFÉRENTIELS
-- ===========================================================================

-- Les 6 rôles de la cartographie fonctionnelle
INSERT INTO comptes.role (libelle, description, created_at, updated_at)
SELECT libelle, description, now() - interval '5 years', now() - interval '5 years'
FROM (VALUES
    ('client',                 'Client de la GPA B2C : compte, commandes, réservations, avis'),
    ('fournisseur',            'Vendeur de la marketplace (GPA B2B) : boutique, produits, stocks'),
    ('commercial',             'Gère un portefeuille de fournisseurs (GPA B2B) et consulte les livraisons'),
    ('livreur',                'Effectue les tournées (GPA livraison)'),
    ('responsable_logistique', 'Planifie les tournées et y affecte les livreurs (GPA livraison)'),
    ('admin',                  'Administrateur de toutes les applications')
) AS r(libelle, description);

-- Moyens de paiement (le chèque n'est plus accepté : actif = false, mais il
-- reste référencé par d'anciens paiements)
INSERT INTO ventes.mode_paiement (libelle, actif, created_at, updated_at)
SELECT libelle, actif, now() - interval '5 years', now() - interval '5 years'
FROM (VALUES ('Carte bancaire', true), ('PayPal', true), ('Apple Pay', true),
             ('Google Pay', true), ('Virement bancaire', true), ('Chèque', false)) AS m(libelle, actif);

-- Catégories : rayons parents, puis sous-rayons (association réflexive
-- est_sous_categorie_de), puis rayons transversaux sans parent
INSERT INTO catalogue.categorie (nom, description, created_at, updated_at)
SELECT nom,
       CASE type_produit WHEN 'physique' THEN 'Rayon de produits physiques' ELSE 'Rayon de prestations' END,
       now() - interval '5 years', now() - interval '5 years'
FROM ref_parent
ORDER BY type_produit DESC, rang;

INSERT INTO catalogue.categorie (id_categorie_parent, nom, description, created_at, updated_at)
SELECT p.id_categorie, s.nom, 'Sous-rayon de « ' || s.parent || ' »', now() - interval '5 years', now() - interval '5 years'
FROM (SELECT parent, nom FROM ref_sous_cat_physique
      UNION ALL
      SELECT parent, nom FROM ref_sous_cat_service) s
JOIN catalogue.categorie p ON p.nom = s.parent
ORDER BY s.parent, s.nom;

INSERT INTO catalogue.categorie (nom, description, created_at, updated_at)
SELECT nom, description, now() - interval '3 years', now() - interval '3 years'
FROM (VALUES ('Promotions',      'Sélection transversale : produits en promotion'),
             ('Nouveautés',      'Sélection transversale : nouveaux produits'),
             ('Made in France',  'Sélection transversale : fabrication française'),
             ('Éco-responsable', 'Sélection transversale : produits et services éco-responsables')) AS t(nom, description);


-- ===========================================================================
-- 2. COMPTES
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 2.1 Utilisateurs (60 000). Le hash de mot de passe est un faux hash au
--     format bcrypt : aucun vrai mot de passe n'est stocké.
-- ---------------------------------------------------------------------------
INSERT INTO comptes.utilisateur (id_utilisateur, nom, prenom, email, mot_de_passe_hash, telephone,
                                 date_inscription, statut, created_at, updated_at)
SELECT g.id, g.nom, g.prenom,
       -- prenom.nom.id@exemple.fr, sans accents ni espaces (l'id garantit l'unicité)
       translate(lower(g.prenom || '.' || g.nom), 'àâäéèêëîïôöùûüç ''', 'aaaeeeeiioouuuc-')
           || '.' || g.id || '@' || pg_temp.au_hasard(ARRAY['exemple.fr', 'exemple.com', 'exemple.net']),
       '$2b$12$' || substr(md5('mdp' || g.id) || md5('sel' || g.id), 1, 53),
       CASE WHEN random() < 0.85
            THEN '0' || pg_temp.entre(6, 7) || ' ' || to_char(pg_temp.entre(0, 99), 'FM00') || ' '
                 || to_char(pg_temp.entre(0, 99), 'FM00') || ' ' || to_char(pg_temp.entre(0, 99), 'FM00')
                 || ' ' || to_char(pg_temp.entre(0, 99), 'FM00')
       END,
       g.date_inscription, g.statut, g.date_inscription, g.date_inscription
FROM (
    SELECT i AS id,
           pg_temp.au_hasard(l.prenoms) AS prenom,
           pg_temp.au_hasard(l.noms)    AS nom,
           now() - make_interval(days => CASE
               WHEN i <=  2720 THEN pg_temp.entre(1100, 1800)   -- personnel : 3 à 5 ans
               WHEN i <= 12720 THEN pg_temp.entre(1500, 1850)   -- fournisseurs : 4 à 5 ans
               WHEN i <= 50000 THEN pg_temp.entre(790, 1150)    -- anciens clients : plus de 2 ans
               ELSE                 pg_temp.entre(1, 720)       -- clients récents
           END) - random() * interval '1 day' AS date_inscription,
           CASE WHEN i > 12720
                THEN pg_temp.au_hasard_pondere(ARRAY['actif', 'suspendu', 'ferme'], ARRAY[97, 2, 1])
                ELSE 'actif'
           END AS statut
    FROM generate_series(1, 60000) AS i
    CROSS JOIN ref_listes l
) g;

-- ---------------------------------------------------------------------------
-- 2.2 Rôles des utilisateurs (≈ 70 000) : un rôle selon la plage d'id, et
--     les fournisseurs sont aussi clients (ils achètent sur la marketplace).
-- ---------------------------------------------------------------------------
INSERT INTO comptes.utilisateur_role (id_utilisateur, id_role, created_at, updated_at)
SELECT u.id_utilisateur, r.id_role, u.date_inscription, u.date_inscription
FROM comptes.utilisateur u
JOIN comptes.role r ON r.libelle = CASE
        WHEN u.id_utilisateur <=    20 THEN 'admin'
        WHEN u.id_utilisateur <=   520 THEN 'commercial'
        WHEN u.id_utilisateur <=   720 THEN 'responsable_logistique'
        WHEN u.id_utilisateur <=  2720 THEN 'livreur'
        WHEN u.id_utilisateur <= 12720 THEN 'fournisseur'
        ELSE 'client' END
UNION ALL
SELECT u.id_utilisateur, r.id_role, u.date_inscription, u.date_inscription
FROM comptes.utilisateur u
JOIN comptes.role r ON r.libelle = 'client'
WHERE u.id_utilisateur BETWEEN 2721 AND 12720;

-- ---------------------------------------------------------------------------
-- 2.3 Vendeurs (10 000). 6 sur 7 sont suivis par un commercial (répartis de
--     façon régulière sur les 500 commerciaux, ≈ 17 fournisseurs chacun).
-- ---------------------------------------------------------------------------
INSERT INTO comptes.vendeur (id_vendeur, id_utilisateur, id_commercial, nom_boutique, description,
                             email_contact, telephone_contact, statut, created_at, updated_at)
SELECT v.id_vendeur, v.id_utilisateur, v.id_commercial, v.nom_boutique,
       'Boutique spécialisée : ' || p.nom || '.',
       'contact.boutique' || v.id_vendeur || '@exemple.fr',
       '02 ' || to_char(pg_temp.entre(0, 99), 'FM00') || ' ' || to_char(pg_temp.entre(0, 99), 'FM00') || ' '
             || to_char(pg_temp.entre(0, 99), 'FM00') || ' ' || to_char(pg_temp.entre(0, 99), 'FM00'),
       v.statut, v.created_at, v.created_at
FROM (
    SELECT i AS id_vendeur,
           2720 + i AS id_utilisateur,
           CASE WHEN i % 7 <> 0 THEN 21 + i % 500 END AS id_commercial,
           left(pg_temp.au_hasard(l.boutiques_debut) || ' ' || pg_temp.au_hasard(l.boutiques_fin), 50) AS nom_boutique,
           pg_temp.au_hasard_pondere(ARRAY['actif', 'en_attente', 'suspendu', 'ferme'], ARRAY[90, 4, 4, 2]) AS statut,
           u.date_inscription + make_interval(days => pg_temp.entre(1, 30)) AS created_at,
           CASE WHEN i <= 7500 THEN 'physique' ELSE 'immateriel' END AS type_produit
    FROM generate_series(1, 10000) AS i
    JOIN comptes.utilisateur u ON u.id_utilisateur = 2720 + i
    CROSS JOIN ref_listes l
) v
JOIN ref_parent p ON p.type_produit = v.type_produit AND p.rang = v.id_vendeur % p.nb + 1;

-- ---------------------------------------------------------------------------
-- 2.4 Adresses (≈ 78 000) : une adresse par défaut par utilisateur (même id
--     que l'utilisateur), et une seconde adresse pour 30 % d'entre eux.
--     Une seconde adresse sur dix a été supprimée (soft delete).
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_adresse ON COMMIT DROP AS
SELECT x.*, row_number() OVER (ORDER BY x.numero, x.id_utilisateur)::int AS id_adresse
FROM (
    SELECT u.id_utilisateur, u.date_inscription, 1 AS numero,
           pg_temp.entre(1, n.nb) AS k_ville, random() AS r
    FROM comptes.utilisateur u
    CROSS JOIN (SELECT count(*)::int AS nb FROM ref_ville_ponderee) n
    UNION ALL
    SELECT u.id_utilisateur, u.date_inscription, 2,
           pg_temp.entre(1, n.nb), random()
    FROM comptes.utilisateur u
    CROSS JOIN (SELECT count(*)::int AS nb FROM ref_ville_ponderee) n
    WHERE random() < 0.30
) x;

INSERT INTO comptes.adresse (id_adresse, id_utilisateur, libelle, adresse, complement, code_postal, ville,
                             departement, est_par_defaut, created_at, updated_at, deleted_at)
SELECT a.id_adresse, a.id_utilisateur,
       CASE WHEN a.numero = 1 THEN 'Domicile'
            ELSE pg_temp.au_hasard(ARRAY['Travail', 'Parents', 'Résidence secondaire', 'Bureau']) END,
       pg_temp.entre(1, 180) || ' ' || pg_temp.au_hasard(l.rues),
       CASE WHEN random() < 0.15 THEN pg_temp.au_hasard(l.complements) END,
       v.code_postal, v.ville, v.departement,
       a.numero = 1,
       a.date_inscription, a.date_inscription,
       CASE WHEN a.numero = 2 AND a.id_adresse % 10 = 0
            THEN a.date_inscription + (now() - a.date_inscription) * a.r END
FROM t_adresse a
JOIN ref_ville_ponderee v ON v.k = a.k_ville
CROSS JOIN ref_listes l;

-- Seconde adresse encore valide de chaque utilisateur (utilisée par 15 % des commandes)
CREATE TEMP TABLE t_adresse_secondaire ON COMMIT DROP AS
SELECT id_utilisateur, id_adresse
FROM comptes.adresse
WHERE NOT est_par_defaut AND deleted_at IS NULL;

-- ---------------------------------------------------------------------------
-- 2.5 Demandes d'affectation (≈ 13 000) :
--     - une demande acceptée pour chaque fournisseur suivi par un commercial
--       (c'est elle qui a rempli vendeur.id_commercial) ;
--     - 3 000 demandes refusées ou annulées ;
--     - une demande en attente pour chaque fournisseur sans commercial.
-- ---------------------------------------------------------------------------
INSERT INTO comptes.demande_affectation (id_demande, id_commercial, id_vendeur, date_demande, statut,
                                         date_traitement, commentaire, created_at, updated_at)
SELECT row_number() OVER (ORDER BY d.date_demande, d.id_vendeur)::int,
       d.id_commercial, d.id_vendeur, d.date_demande, d.statut,
       d.date_demande + make_interval(days => d.delai),       -- NULL si en attente (delai NULL)
       d.commentaire, d.date_demande,
       coalesce(d.date_demande + make_interval(days => d.delai), d.date_demande)
FROM (
    -- acceptées
    SELECT v.id_commercial, v.id_vendeur,
           v.created_at + make_interval(days => pg_temp.entre(10, 60)) AS date_demande,
           'acceptee' AS statut, pg_temp.entre(1, 5) AS delai,
           'Fournisseur rattaché au portefeuille du commercial' AS commentaire
    FROM comptes.vendeur v
    WHERE v.id_commercial IS NOT NULL
    UNION ALL
    -- refusées ou annulées
    SELECT 21 + floor(random() * 500)::int, v.id_vendeur,
           v.created_at + random() * (now() - interval '15 days' - v.created_at),
           pg_temp.au_hasard_pondere(ARRAY['refusee', 'annulee'], ARRAY[70, 30]),
           pg_temp.entre(1, 10),
           NULL
    FROM (SELECT pg_temp.entre(1, 10000) AS id_vendeur FROM generate_series(1, 3000)) t
    JOIN comptes.vendeur v USING (id_vendeur)
    UNION ALL
    -- en attente (au plus une par fournisseur : index unique partiel)
    SELECT 21 + floor(random() * 500)::int, v.id_vendeur,
           now() - random() * interval '30 days',
           'en_attente', NULL, 'Demande à traiter par un administrateur'
    FROM comptes.vendeur v
    WHERE v.id_commercial IS NULL
) d;


-- ===========================================================================
-- 3. CATALOGUE
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 3.1 Tirage des produits physiques (35 000, id 1 à 35 000) : chaque vendeur
--     « physique » a un rayon de spécialité ; le produit prend un sous-rayon
--     au hasard dans ce rayon, puis un article, un prix, un poids... selon
--     le profil du sous-rayon.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_pp ON COMMIT DROP AS
WITH tirage AS (
    SELECT i AS id_produit, pg_temp.entre(1, 7500) AS id_vendeur
    FROM generate_series(1, 35000) AS i
), sous_rayon AS (
    SELECT t.*, p.nom AS parent, pg_temp.entre(1, p.nb_sous) AS rang
    FROM tirage t
    JOIN ref_parent p ON p.type_produit = 'physique' AND p.rang = t.id_vendeur % p.nb + 1
)
SELECT s.id_produit, s.id_vendeur, c.nom AS categorie,
       left(pg_temp.au_hasard(c.articles) || ' ' || pg_temp.au_hasard(l.qualificatifs)
            || ' - ' || pg_temp.au_hasard(l.marques), 150) AS nom,
       'Rayon ' || c.parent || ' > ' || c.nom || '. ' || pg_temp.au_hasard(l.phrases_produit) AS description,
       pg_temp.montant_entre(c.prix_min, c.prix_max) AS prix_ht,
       c.taux_tva,
       round(c.poids_min + random()::numeric * (c.poids_max - c.poids_min), 3) AS poids,
       CASE c.gamme_taille
            WHEN 'vetement' THEN pg_temp.au_hasard(ARRAY['XS', 'S', 'M', 'L', 'XL', 'XXL'])
            WHEN 'pointure' THEN pg_temp.entre(36, 46)::text
            WHEN 'unique'   THEN 'TU'
       END AS taille,
       CASE WHEN c.avec_couleur THEN pg_temp.au_hasard(l.couleurs) END AS couleur,
       now() - make_interval(days => pg_temp.entre(760, 1400)) AS created_at
FROM sous_rayon s
JOIN ref_sous_cat_physique c ON c.parent = s.parent AND c.rang = s.rang
CROSS JOIN ref_listes l;

-- ---------------------------------------------------------------------------
-- 3.2 Tirage des prestations (15 000, id 35 001 à 50 000), même principe
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_ps ON COMMIT DROP AS
WITH tirage AS (
    SELECT i AS id_produit, pg_temp.entre(7501, 10000) AS id_vendeur
    FROM generate_series(35001, 50000) AS i
), sous_rayon AS (
    SELECT t.*, p.nom AS parent, pg_temp.entre(1, p.nb_sous) AS rang
    FROM tirage t
    JOIN ref_parent p ON p.type_produit = 'immateriel' AND p.rang = t.id_vendeur % p.nb + 1
)
SELECT s.id_produit, s.id_vendeur, c.nom AS categorie, c.type_ressource,
       left(pg_temp.au_hasard(c.intitules) || ' - ' || pg_temp.au_hasard(l.niveaux), 150) AS nom,
       'Rayon ' || c.parent || ' > ' || c.nom || '. ' || pg_temp.au_hasard(l.phrases_service) AS description,
       pg_temp.montant_entre(c.prix_min, c.prix_max) AS prix_ht,
       c.taux_tva,
       pg_temp.au_hasard(c.durees) AS duree,
       pg_temp.au_hasard(c.modes) AS mode_prestation,
       (c.type_ressource <> 'conseil' OR random() < 0.7) AS necessite_reservation,
       pg_temp.entre(1, c.employes_max) AS nb_employes,
       c.capacite_min, c.capacite_max,
       pg_temp.entre(1, 3) AS nb_creneaux,
       now() - make_interval(days => pg_temp.entre(760, 1400)) AS created_at
FROM sous_rayon s
JOIN ref_sous_cat_service c ON c.parent = s.parent AND c.rang = s.rang
CROSS JOIN ref_listes l;

-- ---------------------------------------------------------------------------
-- 3.3 Produits (50 000). Le statut suit celui du vendeur : un vendeur en
--     attente de validation n'a que des brouillons, un vendeur suspendu ou
--     fermé n'a plus de produit en vente.
-- ---------------------------------------------------------------------------
INSERT INTO catalogue.produit (id_produit, id_vendeur, nom, description, prix_ht, taux_tva, statut,
                               type_produit, created_at, updated_at)
SELECT t.id_produit, t.id_vendeur, t.nom, t.description, t.prix_ht, t.taux_tva,
       CASE v.statut
            WHEN 'actif'      THEN pg_temp.au_hasard_pondere(ARRAY['actif', 'inactif', 'brouillon'], ARRAY[88, 7, 5])
            WHEN 'en_attente' THEN 'brouillon'
            ELSE 'inactif'
       END,
       t.type_produit, t.created_at,
       least(t.created_at + make_interval(days => pg_temp.entre(0, 400)), now())
FROM (SELECT id_produit, id_vendeur, nom, description, prix_ht, taux_tva, 'physique' AS type_produit, created_at FROM t_pp
      UNION ALL
      SELECT id_produit, id_vendeur, nom, description, prix_ht, taux_tva, 'immateriel', created_at FROM t_ps) t
JOIN comptes.vendeur v USING (id_vendeur);

-- Soft delete : 15 % des produits inactifs ont été supprimés par leur vendeur.
-- Les tables filles (détail, catégories) reprennent la même date plus bas,
-- comme l'aurait fait le trigger de cascade.
UPDATE catalogue.produit
   SET deleted_at = least(updated_at + make_interval(days => pg_temp.entre(1, 60)), now())
 WHERE statut = 'inactif'
   AND random() < 0.15;

-- ---------------------------------------------------------------------------
-- 3.4 Détail des produits physiques (35 000) : poids, dimensions, couleur,
--     taille, frais de livraison selon le poids.
-- ---------------------------------------------------------------------------
INSERT INTO catalogue.produit_physique (id_produit, poids, longueur, largeur, hauteur, frais_livraison,
                                        reference_sku, couleur, taille, created_at, updated_at, deleted_at)
SELECT t.id_produit, t.poids,
       pg_temp.montant_entre(10, 80), pg_temp.montant_entre(5, 60), pg_temp.montant_entre(1, 50),
       CASE WHEN t.poids < 1 THEN 4.90 WHEN t.poids < 5 THEN 6.90 WHEN t.poids < 20 THEN 12.90 ELSE 29.90 END,
       'SKU-' || lpad(t.id_produit::text, 6, '0'),
       t.couleur, t.taille,
       p.created_at, p.updated_at, p.deleted_at
FROM t_pp t
JOIN catalogue.produit p USING (id_produit);

-- ---------------------------------------------------------------------------
-- 3.5 Détail des prestations (15 000) : durée d'intervention, nombre
--     d'employés nécessaires, mode, ressource en ligne si distanciel.
-- ---------------------------------------------------------------------------
INSERT INTO catalogue.produit_immateriel (id_produit, type_ressource, duree_intervention_minutes, mode_prestation,
                                          necessite_reservation, url_ressource, nb_employes_necessaires,
                                          created_at, updated_at, deleted_at)
SELECT t.id_produit, t.type_ressource, t.duree, t.mode_prestation, t.necessite_reservation,
       CASE WHEN t.mode_prestation IN ('distanciel', 'hybride')
            THEN 'https://ressources.exemple.fr/prestation/' || t.id_produit END,
       t.nb_employes,
       p.created_at, p.updated_at, p.deleted_at
FROM t_ps t
JOIN catalogue.produit p USING (id_produit);

-- ---------------------------------------------------------------------------
-- 3.6 Produit - catégorie (≈ 66 000) : le sous-rayon du produit, plus une
--     sélection transversale pour un produit sur trois (association N:N).
-- ---------------------------------------------------------------------------
INSERT INTO catalogue.produit_categorie (id_produit, id_categorie, created_at, updated_at, deleted_at)
SELECT p.id_produit, c.id_categorie, p.created_at, p.created_at, p.deleted_at
FROM (SELECT id_produit, categorie FROM t_pp
      UNION ALL
      SELECT id_produit, categorie FROM t_ps) t
JOIN catalogue.produit p USING (id_produit)
JOIN catalogue.categorie c ON c.nom = t.categorie
UNION ALL
SELECT p.id_produit, c.id_categorie, p.created_at, p.created_at, p.deleted_at
FROM (SELECT id_produit,
             pg_temp.au_hasard(ARRAY['Promotions', 'Nouveautés', 'Made in France', 'Éco-responsable']) AS categorie
      FROM catalogue.produit
      WHERE random() < 0.33) t
JOIN catalogue.produit p USING (id_produit)
JOIN catalogue.categorie c ON c.nom = t.categorie;


-- ===========================================================================
-- 4. STOCK ET CRÉNEAUX
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 4.1 Entrepôts (≈ 10 500) : chaque vendeur de produits physiques a un
--     entrepôt principal (même id que le vendeur), 40 % en ont un second
--     (inactif une fois sur dix). Entrepôts en métropole uniquement.
-- ---------------------------------------------------------------------------
INSERT INTO stock.entrepot (id_entrepot, id_vendeur, nom, adresse, code_postal, ville, statut, created_at, updated_at)
SELECT row_number() OVER (ORDER BY e.numero, e.id_vendeur)::int,
       e.id_vendeur,
       CASE e.numero WHEN 1 THEN 'Entrepôt principal - ' ELSE 'Dépôt secondaire - ' END || v.ville,
       'ZA ' || pg_temp.au_hasard(ARRAY['des Landes', 'du Moulin', 'de la Gare', 'Les Portes', 'du Parc'])
             || ', ' || pg_temp.entre(1, 60) || ' rue de l''Industrie',
       v.code_postal, v.ville,
       CASE WHEN e.numero = 2 AND random() < 0.10 THEN 'inactif' ELSE 'actif' END,
       e.created_at, e.created_at
FROM (
    SELECT id_vendeur, created_at, 1 AS numero, pg_temp.entre(1, n.nb) AS k_ville
    FROM comptes.vendeur CROSS JOIN (SELECT count(*)::int AS nb FROM ref_ville_metropole) n
    WHERE id_vendeur <= 7500
    UNION ALL
    SELECT id_vendeur, created_at + interval '1 year', 2, pg_temp.entre(1, n.nb)
    FROM comptes.vendeur CROSS JOIN (SELECT count(*)::int AS nb FROM ref_ville_metropole) n
    WHERE id_vendeur <= 7500 AND random() < 0.40
) e
JOIN ref_ville_metropole v ON v.k = e.k_ville;

-- ---------------------------------------------------------------------------
-- 4.2 Stocks (≈ 43 000) : chaque produit physique est stocké dans l'entrepôt
--     principal de son vendeur, et dans le dépôt secondaire 6 fois sur 10.
--     La quantité réservée est calculée plus tard (section 9), à partir des
--     commandes en cours.
-- ---------------------------------------------------------------------------
INSERT INTO stock.stock (id_stock, id_entrepot, id_produit, quantite_physique, quantite_reservee,
                         seuil_alerte, emplacement, created_at, updated_at, deleted_at)
SELECT row_number() OVER (ORDER BY x.id_produit, x.id_entrepot)::int,
       x.id_entrepot, x.id_produit,
       CASE WHEN random() < 0.05 THEN 0 ELSE pg_temp.entre(1, 300) END,   -- 5 % de ruptures
       0,
       pg_temp.entre(5, 20),
       chr(65 + pg_temp.entre(0, 11)) || '-' || to_char(pg_temp.entre(1, 40), 'FM00') || '-' || pg_temp.entre(1, 5),
       x.created_at, x.created_at, x.deleted_at
FROM (
    SELECT p.id_produit, e.id_entrepot, greatest(p.created_at, e.created_at) AS created_at, p.deleted_at
    FROM catalogue.produit p
    JOIN stock.entrepot e ON e.id_vendeur = p.id_vendeur
    WHERE p.type_produit = 'physique'
      AND (e.id_entrepot = p.id_vendeur OR random() < 0.6)
) x;

-- ---------------------------------------------------------------------------
-- 4.3 Créneaux (≈ 22 000) : 1 à 3 créneaux par prestation en vente qui se
--     réserve, répartis de -23 mois à +3 mois, entre 8 h et 17 h.
--     Lieu et/ou lien de visio selon le mode de la prestation.
--     nb_resa = nombre de réservations qui seront créées (jamais plus que la
--     capacité : c'est la règle du trigger de capacité).
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_creneau ON COMMIT DROP AS
WITH tirage AS (
    SELECT ps.id_produit, ps.duree, ps.mode_prestation, ps.type_ressource, g.n,
           date_trunc('day', now() - interval '23 months' + interval '26 months' * random())
               + make_interval(hours => pg_temp.entre(8, 17)) AS date_debut,
           pg_temp.entre(ps.capacite_min, ps.capacite_max) AS capacite,
           pg_temp.au_hasard(v.villes) AS ville,
           random() AS r_annule,
           pg_temp.entre(0, 2) AS demande
    FROM t_ps ps
    JOIN catalogue.produit p ON p.id_produit = ps.id_produit AND p.statut = 'actif' AND p.deleted_at IS NULL
    CROSS JOIN LATERAL generate_series(1, ps.nb_creneaux) AS g(n)
    CROSS JOIN (SELECT array_agg(DISTINCT ville) AS villes FROM ref_ville WHERE zone IS NOT NULL) v
    WHERE ps.necessite_reservation
)
SELECT row_number() OVER (ORDER BY t.date_debut, t.id_produit, t.n)::int AS id_creneau,
       t.*,
       t.date_debut + make_interval(mins => t.duree) AS date_fin,
       least(t.capacite, t.demande) AS nb_resa,
       CASE WHEN t.r_annule < 0.03 THEN 'annule'
            WHEN t.date_debut + make_interval(mins => t.duree) < now() THEN 'termine'
            ELSE 'ouvert'                       -- « complet » calculé en section 9
       END AS statut
FROM tirage t;

INSERT INTO stock.creneau (id_creneau, id_produit, date_debut, date_fin, capacite, lieu, lien_visioconference,
                           statut, created_at, updated_at)
SELECT c.id_creneau, c.id_produit, c.date_debut, c.date_fin, c.capacite,
       CASE WHEN c.mode_prestation IN ('presentiel', 'hybride') THEN
            CASE c.type_ressource
                 WHEN 'intervention' THEN 'Au domicile du client'
                 WHEN 'conseil'      THEN 'Chez le client ou en agence, ' || c.ville
                 ELSE 'Salle ' || pg_temp.entre(1, 12) || ', centre de formation de ' || c.ville
            END
       END,
       CASE WHEN c.mode_prestation IN ('distanciel', 'hybride')
            THEN 'https://visio.exemple.fr/' || substr(md5('creneau' || c.id_creneau), 1, 12) END,
       c.statut,
       least(c.date_debut - interval '45 days', now()), least(c.date_debut - interval '45 days', now())
FROM t_creneau c;


-- ===========================================================================
-- 5. PLANNING DES TOURNÉES
-- Une tournée par zone (20 zones de métropole) et par jour ouvré (lundi au
-- samedi), de -24 mois à +3 semaines : ≈ 12 900 tournées. Elle est créée
-- avant les commandes, comme dans la réalité (planning établi à l'avance).
-- ===========================================================================

INSERT INTO livraison.tournee (id_tournee, date_tournee, zone, statut, created_at, updated_at)
SELECT row_number() OVER (ORDER BY d.jour, z.rang)::int,
       d.jour, z.zone,
       CASE WHEN d.jour < current_date THEN 'terminee'
            WHEN d.jour = current_date THEN 'en_cours'
            ELSE 'planifiee' END,                -- tournées sans colis annulées en section 9
       d.jour - interval '14 days', d.jour - interval '14 days'
FROM (SELECT g::date AS jour
      FROM generate_series((now() - interval '24 months')::date, current_date + 21, interval '1 day') AS g) d
CROSS JOIN ref_zone_liste z
WHERE extract(isodow FROM d.jour) <> 7;            -- pas de tournée le dimanche

-- Livreurs (≈ 18 000 affectations) : chaque zone a son équipe de 100 livreurs
-- (2 000 livreurs / 20 zones) qui tournent d'un jour à l'autre ; 40 % des
-- tournées ont un second livreur (un ou des livreurs par tournée).
INSERT INTO livraison.tournee_livreur (id_tournee, id_livreur, created_at, updated_at)
SELECT t.id_tournee,
       721 + (z.rang - 1) * e.taille + (t.date_tournee - date '2020-01-01') % e.taille,
       t.created_at, t.created_at
FROM livraison.tournee t
JOIN ref_zone_liste z ON z.zone = t.zone
CROSS JOIN (SELECT 2000 / count(*)::int AS taille FROM ref_zone_liste) e
UNION ALL
SELECT t.id_tournee,
       721 + (z.rang - 1) * e.taille + (t.date_tournee - date '2020-01-01' + e.taille / 2) % e.taille,
       t.created_at, t.created_at
FROM livraison.tournee t
JOIN ref_zone_liste z ON z.zone = t.zone
CROSS JOIN (SELECT 2000 / count(*)::int AS taille FROM ref_zone_liste) e
WHERE random() < 0.40;


-- ===========================================================================
-- 6. VENTES
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 6.1 Tirage des commandes de produits physiques (40 000, id 1 à 40 000).
--     15 % sont passées ces 8 derniers jours (pic du Black Friday et de
--     Noël) : ce sont elles qui remplissent les tournées de la semaine
--     prochaine. Les autres sont réparties sur 24 mois, toujours après
--     l'inscription du client.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_cmd ON COMMIT DROP AS
WITH tirage AS (
    SELECT i AS id_commande,
           pg_temp.entre(12721, 60000) AS id_utilisateur,
           random() AS r_pic, random() AS r_date, random() AS r_adresse, random() AS r_annule, random() AS r_paye,
           pg_temp.au_hasard_pondere(ARRAY['domicile', 'point_relais', 'retrait'], ARRAY[70, 25, 5]) AS mode_livraison,
           pg_temp.au_hasard_pondere(ARRAY['1', '2', '3'], ARRAY[50, 35, 15])::int AS nb_lignes,
           pg_temp.entre(2, 8) AS delai                  -- jours entre commande et livraison
    FROM generate_series(1, 40000) AS i
)
SELECT t.id_commande, t.id_utilisateur, t.mode_livraison, t.nb_lignes, t.delai, t.r_annule, t.r_paye,
       CASE WHEN t.r_adresse < 0.15 AND a2.id_adresse IS NOT NULL
            THEN a2.id_adresse ELSE t.id_utilisateur END AS id_adresse,
       CASE WHEN t.r_pic < 0.15
            THEN greatest(u.date_inscription, now() - interval '8 days' * t.r_date)
            ELSE greatest(u.date_inscription, now() - interval '24 months')
                 + (now() - greatest(u.date_inscription, now() - interval '24 months')) * t.r_date
       END AS date_commande
FROM tirage t
JOIN comptes.utilisateur u ON u.id_utilisateur = t.id_utilisateur
LEFT JOIN t_adresse_secondaire a2 ON a2.id_utilisateur = t.id_utilisateur;

ALTER TABLE t_cmd ADD COLUMN departement text, ADD COLUMN zone text, ADD COLUMN date_prevue date,
                  ADD COLUMN statut text, ADD COLUMN cle text, ADD COLUMN id_livraison int;

-- Zone de livraison (d'après le département de l'adresse)
UPDATE t_cmd t
   SET departement = a.departement, zone = z.zone
  FROM comptes.adresse a
  JOIN ref_zone z ON z.departement = a.departement
 WHERE a.id_adresse = t.id_adresse;

-- Date de livraison prévue : 2 à 8 jours après la commande, jamais un dimanche
UPDATE t_cmd
   SET date_prevue = date_commande::date + delai
                   + CASE WHEN extract(isodow FROM date_commande::date + delai) = 7 THEN 1 ELSE 0 END;

-- Statut provisoire ; « a_livrer » sera remplacé par le statut de la livraison
UPDATE t_cmd
   SET statut = CASE
        WHEN r_annule < 0.07 THEN 'annulee'
        WHEN mode_livraison = 'retrait'
             THEN CASE WHEN date_commande < now() - interval '3 days' THEN 'livree' ELSE 'payee' END
        WHEN date_commande > now() - interval '1 day' AND r_paye < 0.35 THEN 'en_attente'   -- pas encore payée
        ELSE 'a_livrer'
   END;

-- ---------------------------------------------------------------------------
-- 6.2 Regroupement des commandes en livraisons (association N:N
--     livraison_commande) : une livraison = un arrêt de la tournée.
--     - à domicile : une livraison par adresse et par jour ;
--     - en point relais : les commandes d'une même zone et d'un même jour
--       sont regroupées sur 3 points relais, donc une livraison porte souvent
--       plusieurs commandes.
--     Statut selon la date prévue : passée (livrée, parfois échec ou retour),
--     aujourd'hui (en cours), à venir (en préparation).
-- ---------------------------------------------------------------------------
UPDATE t_cmd
   SET cle = CASE WHEN mode_livraison = 'point_relais'
                  THEN 'PR-' || coalesce(zone, departement) || '-' || (id_commande % 3)
                  ELSE 'DOM-' || id_adresse END
 WHERE statut = 'a_livrer';

CREATE TEMP TABLE t_liv ON COMMIT DROP AS
SELECT row_number() OVER (ORDER BY g.date_prevue, g.cle)::int AS id_livraison,
       g.*,
       CASE WHEN g.date_prevue > current_date THEN 'en_preparation'
            WHEN g.date_prevue = current_date THEN 'en_cours'
            ELSE pg_temp.au_hasard_pondere(ARRAY['livree', 'echec', 'retournee'], ARRAY[97, 2, 1])
       END AS statut
FROM (SELECT date_prevue, cle,
             min(zone) AS zone, min(mode_livraison) AS mode_livraison,
             min(date_commande) AS premiere_commande
      FROM t_cmd
      WHERE statut = 'a_livrer'
      GROUP BY date_prevue, cle) g;

-- Statut définitif de la commande, déduit de sa livraison
UPDATE t_cmd t
   SET id_livraison = l.id_livraison,
       statut = CASE l.statut
                     WHEN 'livree' THEN 'livree'
                     WHEN 'en_preparation'
                          THEN CASE WHEN t.date_prevue <= current_date + 2 THEN 'en_preparation' ELSE 'payee' END
                     ELSE 'expediee'           -- en cours, échec, retour : le colis a quitté l'entrepôt
                END
  FROM t_liv l
 WHERE l.date_prevue = t.date_prevue AND l.cle = t.cle AND t.statut = 'a_livrer';

-- ---------------------------------------------------------------------------
-- 6.3 Tirage des réservations de créneaux : chaque réservation correspond
--     à une commande « prestation » d'une seule ligne (id de commande
--     40 000 + rang), passée par un client ancien 1 à 20 jours avant le
--     créneau, et jamais dans le futur.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_resa ON COMMIT DROP AS
WITH tirage AS (
    SELECT c.id_creneau, c.id_produit, c.date_debut, c.date_fin, c.statut AS statut_creneau, g.n,
           pg_temp.entre(12721, 50000) AS id_utilisateur,
           random() AS r_annule, random() AS r_absent,
           c.date_debut - interval '1 day' * (1 + random() * 19) AS date_commande
    FROM t_creneau c
    CROSS JOIN LATERAL generate_series(1, c.nb_resa) AS g(n)
)
SELECT row_number() OVER (ORDER BY t.id_creneau, t.n)::int AS rang,
       t.*,
       CASE WHEN t.statut_creneau = 'annule' OR t.r_annule < 0.05 THEN 'annulee'
            WHEN t.date_fin < now() THEN CASE WHEN t.r_absent < 0.08 THEN 'absent' ELSE 'honoree' END
            ELSE 'confirmee'
       END AS statut_reservation
FROM tirage t
-- Une réservation dont la date tombe dans le futur n'a pas encore eu lieu :
-- un créneau lointain n'a reçu qu'une partie de ses réservations. (Les
-- ramener à aujourd'hui créerait un faux pic de ventes ce mois-ci.)
WHERE t.date_commande <= now();

-- ---------------------------------------------------------------------------
-- 6.4 Commandes (≈ 59 000) : produits physiques, puis prestations.
--     Montants à 0 pour l'instant : ils sont calculés depuis les lignes (6.6).
-- ---------------------------------------------------------------------------
INSERT INTO ventes.commande (id_commande, id_utilisateur, id_adresse, date_commande, statut, mode_livraison,
                             commentaire, created_at, updated_at)
SELECT c.id_commande, c.id_utilisateur, c.id_adresse, c.date_commande, c.statut, c.mode_livraison,
       CASE WHEN random() < 0.08 THEN pg_temp.au_hasard(l.commentaires_commande) END,
       c.date_commande, c.date_commande
FROM t_cmd c
CROSS JOIN ref_listes l
UNION ALL
SELECT 40000 + r.rang, r.id_utilisateur, r.id_utilisateur,      -- adresse par défaut (même id que l'utilisateur)
       r.date_commande,
       CASE r.statut_reservation WHEN 'annulee' THEN 'annulee' WHEN 'confirmee' THEN 'payee' ELSE 'livree' END,
       'sans_livraison', NULL, r.date_commande, r.date_commande
FROM t_resa r;

-- ---------------------------------------------------------------------------
-- 6.5 Lignes de commande (≈ 85 000).
--     Produits physiques : 1 à 3 lignes par commande, sur des produits en
--     vente ; les premiers produits sortent plus souvent (random() au carré)
--     pour avoir des « best-sellers ». Comme le ferait le trigger, la ligne
--     fige nom / prix / TVA et mémorise la ligne de stock où la quantité est
--     réservée (entrepôt principal du vendeur, toujours actif).
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_catalogue_physique ON COMMIT DROP AS
SELECT row_number() OVER (ORDER BY p.id_produit)::int AS k,
       p.id_produit, p.nom, p.prix_ht, p.taux_tva, min(s.id_stock) AS id_stock
FROM catalogue.produit p
JOIN stock.stock s ON s.id_produit = p.id_produit
JOIN stock.entrepot e ON e.id_entrepot = s.id_entrepot AND e.statut = 'actif'
WHERE p.type_produit = 'physique' AND p.statut = 'actif' AND p.deleted_at IS NULL
GROUP BY p.id_produit;

CREATE TEMP TABLE t_ligne ON COMMIT DROP AS
SELECT c.id_commande, c.date_commande, g.n,
       1 + floor(power(random(), 2) * n.nb)::int AS k,
       pg_temp.au_hasard_pondere(ARRAY['1', '2', '3', '4', '5'], ARRAY[70, 18, 6, 3, 3])::int AS quantite
FROM t_cmd c
CROSS JOIN LATERAL generate_series(1, c.nb_lignes) AS g(n)
CROSS JOIN (SELECT count(*)::int AS nb FROM t_catalogue_physique) n;

INSERT INTO ventes.ligne_commande (id_ligne, id_commande, id_produit, id_stock, quantite, prix_unitaire_ht,
                                   taux_tva, nom_produit, created_at, updated_at)
SELECT row_number() OVER (ORDER BY x.id_commande, x.n)::int,
       x.id_commande, x.id_produit, x.id_stock, x.quantite, x.prix_ht, x.taux_tva, x.nom,
       x.date_commande, x.date_commande
FROM (SELECT DISTINCT ON (l.id_commande, cp.id_produit)       -- pas deux fois le même produit dans une commande
             l.id_commande, l.n, l.quantite, l.date_commande,
             cp.id_produit, cp.id_stock, cp.prix_ht, cp.taux_tva, cp.nom
      FROM t_ligne l
      JOIN t_catalogue_physique cp ON cp.k = l.k
      ORDER BY l.id_commande, cp.id_produit, l.n) x;

-- Prestations : une ligne d'une place par réservation, sans stock
INSERT INTO ventes.ligne_commande (id_ligne, id_commande, id_produit, id_stock, quantite, prix_unitaire_ht,
                                   taux_tva, nom_produit, created_at, updated_at)
SELECT o.dernier + r.rang, 40000 + r.rang, r.id_produit, NULL, 1, p.prix_ht, p.taux_tva, p.nom,
       r.date_commande, r.date_commande
FROM t_resa r
JOIN catalogue.produit p USING (id_produit)
CROSS JOIN (SELECT max(id_ligne) AS dernier FROM ventes.ligne_commande) o;

-- ---------------------------------------------------------------------------
-- 6.6 Montants des commandes : même calcul que le trigger
--     trg_commande_recalculer_montants (TTC = colonne générée).
-- ---------------------------------------------------------------------------
UPDATE ventes.commande c
   SET montant_ht  = t.total_ht,
       montant_tva = t.total_tva
  FROM (SELECT id_commande,
               sum(quantite * prix_unitaire_ht)                            AS total_ht,
               sum(round(quantite * prix_unitaire_ht * taux_tva / 100, 2)) AS total_tva
          FROM ventes.ligne_commande
         WHERE deleted_at IS NULL
         GROUP BY id_commande) t
 WHERE c.id_commande = t.id_commande;

-- ---------------------------------------------------------------------------
-- 6.7 Paiements (≈ 61 000) :
--     - commande payée (ou plus loin) : un paiement accepté, précédé d'une
--       tentative refusée dans 5 % des cas ;
--     - commande en attente : un paiement en attente une fois sur deux ;
--     - commande annulée : remboursée (60 %) ou paiement refusé (40 %).
--     Le chèque (désactivé) n'apparaît que sur des commandes anciennes.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_paie ON COMMIT DROP AS
SELECT c.id_commande, c.date_commande, c.statut, c.montant_ttc,
       random() AS r_tentative, random() AS r_issue,
       CASE WHEN c.date_commande < now() - interval '18 months' AND random() < 0.03 THEN 'Chèque'
            ELSE pg_temp.au_hasard_pondere(ARRAY['Carte bancaire', 'PayPal', 'Apple Pay', 'Google Pay', 'Virement bancaire'],
                                           ARRAY[60, 20, 8, 5, 7])
       END AS mode
FROM ventes.commande c;

INSERT INTO ventes.paiement (id_paiement, id_commande, id_mode_paiement, montant, date_paiement, statut,
                             transaction_externe_id, created_at, updated_at)
SELECT y.id_paiement, y.id_commande, y.id_mode_paiement, y.montant, y.date_paiement, y.statut,
       'TX-' || lpad(y.id_paiement::text, 8, '0') || '-' || upper(substr(md5('tx' || y.id_paiement), 1, 8)),
       y.date_paiement, y.date_paiement
FROM (
    SELECT row_number() OVER (ORDER BY x.date_paiement, x.id_commande, x.statut)::int AS id_paiement,
           x.id_commande, m.id_mode_paiement, x.montant_ttc AS montant, x.date_paiement, x.statut
    FROM (
        SELECT id_commande, mode, montant_ttc, date_commande + interval '1 minute' AS date_paiement, 'refuse' AS statut
        FROM t_paie
        WHERE statut NOT IN ('en_attente', 'annulee') AND r_tentative < 0.05
        UNION ALL
        SELECT id_commande, mode, montant_ttc, date_commande + interval '3 minutes',
               CASE WHEN statut = 'en_attente' THEN 'en_attente'
                    WHEN statut = 'annulee' THEN CASE WHEN r_issue < 0.6 THEN 'rembourse' ELSE 'refuse' END
                    ELSE 'accepte' END
        FROM t_paie
        WHERE statut <> 'en_attente' OR r_issue < 0.5
    ) x
    JOIN ventes.mode_paiement m ON m.libelle = x.mode
) y;

-- ---------------------------------------------------------------------------
-- 6.8 Réservations (≈ 19 000), reliées à leur ligne de commande
-- ---------------------------------------------------------------------------
INSERT INTO ventes.reservation (id_reservation, id_creneau, id_utilisateur, id_ligne, date_reservation,
                                nombre_places, statut, commentaire, created_at, updated_at)
SELECT r.rang, r.id_creneau, r.id_utilisateur, l.id_ligne, r.date_commande,
       1, r.statut_reservation,
       CASE WHEN random() < 0.10 THEN pg_temp.au_hasard(rl.commentaires_reservation) END,
       r.date_commande, r.date_commande
FROM t_resa r
JOIN ventes.ligne_commande l ON l.id_commande = 40000 + r.rang
CROSS JOIN ref_listes rl;


-- ===========================================================================
-- 7. LIVRAISONS
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 7.1 Livraisons (≈ 33 000) : rattachées à la tournée de leur zone et de
--     leur date ; l'outre-mer passe par un transporteur (pas de tournée).
-- ---------------------------------------------------------------------------
INSERT INTO livraison.livraison (id_livraison, id_tournee, transporteur, numero_suivi, date_expedition,
                                 date_livraison, frais_livraison, statut, created_at, updated_at)
SELECT l.id_livraison,
       t.id_tournee,
       CASE WHEN l.zone IS NULL THEN pg_temp.au_hasard(ARRAY['Colissimo', 'Chronopost', 'DHL Express'])
            ELSE 'Flotte Marketplace' END,
       'MP' || lpad(l.id_livraison::text, 10, '0'),
       CASE WHEN l.statut <> 'en_preparation' THEN l.date_prevue + time '07:30' END,
       CASE WHEN l.statut = 'livree'
            THEN l.date_prevue + time '07:30' + make_interval(mins => pg_temp.entre(60, 600)) END,
       CASE WHEN l.zone IS NULL THEN 14.90 WHEN l.mode_livraison = 'point_relais' THEN 2.90 ELSE 4.90 END,
       l.statut,
       l.premiere_commande, greatest(l.premiere_commande, least(l.date_prevue + time '18:00', now()))
FROM t_liv l
LEFT JOIN livraison.tournee t ON t.date_tournee = l.date_prevue AND t.zone = l.zone;

-- ---------------------------------------------------------------------------
-- 7.2 Commandes de chaque livraison (≈ 35 000 lignes)
-- ---------------------------------------------------------------------------
INSERT INTO livraison.livraison_commande (id_livraison, id_commande, created_at, updated_at)
SELECT c.id_livraison, c.id_commande, c.date_commande, c.date_commande
FROM t_cmd c
WHERE c.id_livraison IS NOT NULL;


-- ===========================================================================
-- 8. AVIS ET MESSAGERIE
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 8.1 Commentaires (≈ 30 000) : uniquement des clients ayant reçu le produit
--     (commande livrée), un avis au plus par client et par produit.
--     Avis récents en attente de modération, quelques avis rejetés (dont
--     certains supprimés par un administrateur).
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_avis ON COMMIT DROP AS
SELECT x.*,
       pg_temp.au_hasard_pondere(ARRAY['5', '4', '3', '2', '1'], ARRAY[45, 30, 12, 7, 6])::int AS note,
       least(x.date_commande + make_interval(days => pg_temp.entre(3, 30), hours => pg_temp.entre(0, 23)),
             now() - interval '1 hour' * random()) AS date_commentaire,
       random() AS r_texte, random() AS r_moderation
FROM (SELECT DISTINCT ON (c.id_utilisateur, l.id_produit)
             c.id_utilisateur, l.id_produit, c.date_commande
      FROM ventes.ligne_commande l
      JOIN ventes.commande c USING (id_commande)
      WHERE c.statut = 'livree' AND random() < 0.45
      ORDER BY c.id_utilisateur, l.id_produit, c.date_commande) x;

INSERT INTO catalogue.commentaire (id_commentaire, id_utilisateur, id_produit, note, texte, date_commentaire,
                                   statut_moderation, created_at, updated_at, deleted_at)
SELECT row_number() OVER (ORDER BY a.date_commentaire, a.id_utilisateur)::int,
       a.id_utilisateur, a.id_produit, a.note,
       CASE WHEN a.r_texte >= 0.2 THEN
            pg_temp.au_hasard(CASE a.note WHEN 5 THEN l.avis_5 WHEN 4 THEN l.avis_4 WHEN 3 THEN l.avis_3
                                          WHEN 2 THEN l.avis_2 ELSE l.avis_1 END)
       END,                                                        -- 20 % de notes sans texte
       a.date_commentaire,
       CASE WHEN a.date_commentaire > now() - interval '3 days' THEN 'en_attente'
            WHEN a.r_moderation < 0.06 THEN 'rejete'
            ELSE 'publie' END,
       a.date_commentaire, a.date_commentaire,
       CASE WHEN a.date_commentaire <= now() - interval '3 days' AND a.r_moderation < 0.03
            THEN a.date_commentaire + interval '2 days' END
FROM t_avis a
CROSS JOIN ref_listes l;

-- ---------------------------------------------------------------------------
-- 8.2 Messagerie interne (80 000 messages) entre acteurs qui travaillent
--     ensemble : fournisseur et son commercial (50 %), fournisseur et
--     administrateur (20 %), livreur et responsable logistique (20 %),
--     commercial et administrateur (10 %). Sur 12 mois, avec un pic les 7
--     derniers jours (période de Noël) ; 85 % des messages sont lus, 2 %
--     supprimés.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_vendeur_commercial ON COMMIT DROP AS
SELECT row_number() OVER (ORDER BY id_vendeur)::int AS k, id_utilisateur, id_commercial
FROM comptes.vendeur
WHERE id_commercial IS NOT NULL;

CREATE TEMP TABLE t_message ON COMMIT DROP AS
WITH tirage AS (
    SELECT i AS id_message,
           pg_temp.au_hasard_pondere(ARRAY['fournisseur_commercial', 'fournisseur_admin', 'logistique', 'commercial_admin'],
                                     ARRAY[50, 20, 20, 10]) AS type_echange,
           pg_temp.entre(1, n.nb) AS k_vc,
           2720 + pg_temp.entre(1, 10000) AS fournisseur,
           pg_temp.entre(1, 20)     AS admin,
           pg_temp.entre(21, 520)   AS commercial,
           pg_temp.entre(521, 720)  AS responsable,
           pg_temp.entre(721, 2720) AS livreur,
           random() < 0.5 AS sens,                              -- qui écrit à qui
           CASE WHEN random() < 0.10 THEN now() - interval '7 days' * random()
                ELSE now() - interval '365 days' * random() END AS date_envoi,
           random() AS r_lu,
           interval '5 minutes' + interval '48 hours' * random() AS delai_lecture,
           random() AS r_suppr
    FROM generate_series(1, 80000) AS i
    CROSS JOIN (SELECT count(*)::int AS nb FROM t_vendeur_commercial) n
)
SELECT t.*,
       CASE t.type_echange WHEN 'fournisseur_commercial' THEN vc.id_utilisateur
                           WHEN 'fournisseur_admin'      THEN t.fournisseur
                           WHEN 'logistique'             THEN t.livreur
                           ELSE t.commercial END AS acteur_a,
       CASE t.type_echange WHEN 'fournisseur_commercial' THEN vc.id_commercial
                           WHEN 'fournisseur_admin'      THEN t.admin
                           WHEN 'logistique'             THEN t.responsable
                           ELSE t.admin END AS acteur_b
FROM tirage t
JOIN t_vendeur_commercial vc ON vc.k = t.k_vc;

INSERT INTO messagerie.message (id_message, id_expediteur, id_destinataire, sujet, contenu, date_envoi,
                                date_lecture, created_at, updated_at, deleted_at)
SELECT m.id_message,
       CASE WHEN m.sens THEN m.acteur_a ELSE m.acteur_b END,
       CASE WHEN m.sens THEN m.acteur_b ELSE m.acteur_a END,
       pg_temp.au_hasard(CASE m.type_echange WHEN 'logistique' THEN l.sujets_logistique
                                             WHEN 'fournisseur_admin' THEN l.sujets_admin
                                             ELSE l.sujets_commerciaux END),
       pg_temp.au_hasard(CASE m.type_echange WHEN 'logistique' THEN l.contenus_logistique
                                             WHEN 'fournisseur_admin' THEN l.contenus_admin
                                             ELSE l.contenus_commerciaux END),
       m.date_envoi,
       CASE WHEN m.r_lu < 0.85 AND m.date_envoi + m.delai_lecture <= now() THEN m.date_envoi + m.delai_lecture END,
       m.date_envoi,
       CASE WHEN m.r_lu < 0.85 AND m.date_envoi + m.delai_lecture <= now() THEN m.date_envoi + m.delai_lecture
            ELSE m.date_envoi END,
       CASE WHEN m.r_suppr < 0.02 AND m.date_envoi + interval '3 days' <= now() THEN m.date_envoi + interval '3 days' END
FROM t_message m
CROSS JOIN ref_listes l;


-- ===========================================================================
-- 9. DONNÉES CALCULÉES (ce que les triggers auraient fait ligne par ligne)
-- ===========================================================================

-- Stock réservé = quantités des lignes de commandes pas encore expédiées
-- (trigger trg_ligne_commande_reserver_stock). Le physique est augmenté
-- d'autant : ces unités étaient bien en rayon au moment de la commande, et
-- on respecte quantite_reservee <= quantite_physique.
UPDATE stock.stock s
   SET quantite_reservee = t.quantite,
       quantite_physique = s.quantite_physique + t.quantite
  FROM (SELECT l.id_stock, sum(l.quantite) AS quantite
          FROM ventes.ligne_commande l
          JOIN ventes.commande c USING (id_commande)
         WHERE c.statut IN ('en_attente', 'payee', 'en_preparation')
           AND l.id_stock IS NOT NULL AND l.deleted_at IS NULL
         GROUP BY l.id_stock) t
 WHERE s.id_stock = t.id_stock;

-- Créneaux à venir sans place libre : « complet »
-- (trigger trg_reservation_maj_statut_creneau)
UPDATE stock.creneau c
   SET statut = 'complet'
  FROM (SELECT id_creneau, sum(nombre_places) AS places
          FROM ventes.reservation
         WHERE statut <> 'annulee' AND deleted_at IS NULL
         GROUP BY id_creneau) r
 WHERE r.id_creneau = c.id_creneau
   AND c.statut = 'ouvert'
   AND r.places >= c.capacite;

-- Tournées passées sans aucun colis : annulées
UPDATE livraison.tournee t
   SET statut = 'annulee'
 WHERE t.date_tournee < current_date
   AND NOT EXISTS (SELECT 1 FROM livraison.livraison l WHERE l.id_tournee = t.id_tournee);


-- ===========================================================================
-- 10. REMISE EN SERVICE
-- ===========================================================================

-- Triggers réactivés : toute modification faite par les applications à
-- partir de maintenant passe de nouveau par les règles métier.
DO $$
DECLARE
    t record;
BEGIN
    FOR t IN SELECT schemaname, tablename FROM pg_tables
              WHERE schemaname IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie')
    LOOP
        EXECUTE format('ALTER TABLE %I.%I ENABLE TRIGGER USER', t.schemaname, t.tablename);
    END LOOP;
END $$;

-- Compteurs IDENTITY recalés sur le plus grand id de chaque table : le
-- prochain INSERT sans id (application) prendra max + 1 au lieu de 1.
DO $$
DECLARE
    s record;
    v bigint;
BEGIN
    FOR s IN SELECT n.nspname, c.relname, a.attname
               FROM pg_attribute a
               JOIN pg_class c ON c.oid = a.attrelid
               JOIN pg_namespace n ON n.oid = c.relnamespace
              WHERE a.attidentity <> ''
                AND n.nspname IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie')
    LOOP
        EXECUTE format('SELECT coalesce(max(%I), 0) FROM %I.%I', s.attname, s.nspname, s.relname) INTO v;
        PERFORM setval(pg_get_serial_sequence(format('%I.%I', s.nspname, s.relname), s.attname),
                       greatest(v, 1), v > 0);
    END LOOP;
END $$;

COMMIT;

-- Statistiques à jour pour le planificateur de requêtes (choix des index)
ANALYZE;


-- ===========================================================================
-- 11. CONTRÔLES
-- ===========================================================================

-- 11.1 Nombre de lignes par table (comptage exact)
SELECT t.table_schema || '.' || t.table_name AS table_name,
       (xpath('/row/n/text()',
              query_to_xml(format('SELECT count(*) AS n FROM %I.%I', t.table_schema, t.table_name),
                           false, true, '')))[1]::text::int AS nb_lignes
FROM information_schema.tables t
WHERE t.table_schema IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie')
  AND t.table_type = 'BASE TABLE'
ORDER BY 1;

-- 11.2 Cohérence : les règles des triggers sont respectées (0 partout attendu)
SELECT 'Stock réservé différent des commandes en cours' AS controle, count(*) AS anomalies
FROM stock.stock s
LEFT JOIN (SELECT l.id_stock, sum(l.quantite) AS q
             FROM ventes.ligne_commande l JOIN ventes.commande c USING (id_commande)
            WHERE c.statut IN ('en_attente', 'payee', 'en_preparation') AND l.deleted_at IS NULL
            GROUP BY l.id_stock) r USING (id_stock)
WHERE s.quantite_reservee <> coalesce(r.q, 0)
UNION ALL
SELECT 'Ligne servie par le stock d''un autre produit', count(*)
FROM ventes.ligne_commande l JOIN stock.stock s ON s.id_stock = l.id_stock
WHERE s.id_produit <> l.id_produit
UNION ALL
SELECT 'Ligne physique sans stock réservé', count(*)
FROM ventes.ligne_commande l JOIN catalogue.produit_physique pp USING (id_produit)
WHERE l.id_stock IS NULL
UNION ALL
SELECT 'Montant de commande différent de ses lignes', count(*)
FROM ventes.commande c
JOIN (SELECT id_commande, sum(quantite * prix_unitaire_ht) AS ht FROM ventes.ligne_commande GROUP BY id_commande) l
  USING (id_commande)
WHERE c.montant_ht <> l.ht
UNION ALL
SELECT 'Commande sans ligne', count(*)
FROM ventes.commande c
WHERE NOT EXISTS (SELECT 1 FROM ventes.ligne_commande l WHERE l.id_commande = c.id_commande)
UNION ALL
SELECT 'Commande antérieure à l''inscription du client', count(*)
FROM ventes.commande c JOIN comptes.utilisateur u USING (id_utilisateur)
WHERE c.date_commande < u.date_inscription
UNION ALL
SELECT 'Créneau au-delà de sa capacité', count(*)
FROM stock.creneau c
JOIN (SELECT id_creneau, sum(nombre_places) AS places FROM ventes.reservation
       WHERE statut <> 'annulee' AND deleted_at IS NULL GROUP BY id_creneau) r USING (id_creneau)
WHERE r.places > c.capacite
UNION ALL
SELECT 'Réservation sur une autre prestation que sa ligne', count(*)
FROM ventes.reservation r
JOIN ventes.ligne_commande l ON l.id_ligne = r.id_ligne
JOIN stock.creneau c ON c.id_creneau = r.id_creneau
WHERE l.id_produit <> c.id_produit
UNION ALL
SELECT 'Livraison d''une commande annulée ou non payée', count(*)
FROM livraison.livraison_commande lc JOIN ventes.commande c USING (id_commande)
WHERE c.statut IN ('annulee', 'en_attente')
UNION ALL
SELECT 'Paiement accepté différent du montant TTC', count(*)
FROM ventes.paiement p JOIN ventes.commande c USING (id_commande)
WHERE p.statut = 'accepte' AND p.montant <> c.montant_ttc
UNION ALL
SELECT 'Avis d''un client qui n''a pas reçu le produit', count(*)
FROM catalogue.commentaire a
WHERE NOT EXISTS (SELECT 1 FROM ventes.commande c JOIN ventes.ligne_commande l USING (id_commande)
                   WHERE c.id_utilisateur = a.id_utilisateur AND l.id_produit = a.id_produit
                     AND c.statut = 'livree');
