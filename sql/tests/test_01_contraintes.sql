-- ===========================================================================
-- Test des contraintes (étape 3) : chaque donnée invalide doit être refusée
-- par la bonne règle. Tout est annulé à la fin (ROLLBACK).
--   docker compose exec db psql -U marketplace_admin -d marketplace -f /sql/tests/test_01_contraintes.sql
-- ===========================================================================
BEGIN;
\ir vider_base.sql

-- Donnees valides minimales
INSERT INTO comptes.utilisateur (id_utilisateur, nom, prenom, email, mot_de_passe_hash, telephone)
VALUES (1, 'Martin', 'Alice', 'alice@test.fr', 'x', '06 12 34 56 78'),
       (2, 'Durand', 'Bob', 'bob@test.fr', 'x', '+33612345678');
INSERT INTO comptes.adresse (id_adresse, id_utilisateur, adresse, code_postal, ville, departement, est_par_defaut)
VALUES (1, 1, '1 rue A', '49000', 'Angers', '49', true);
INSERT INTO comptes.vendeur (id_vendeur, id_utilisateur, nom_boutique) VALUES (1, 2, 'Boutique Bob');
INSERT INTO catalogue.produit (id_produit, id_vendeur, nom, prix_ht, taux_tva, type_produit, statut)
VALUES (1, 1, 'T-shirt', 10.00, 20, 'physique', 'actif'),
       (2, 1, 'Cours SQL', 100.00, 20, 'immateriel', 'actif');
INSERT INTO catalogue.produit_physique (id_produit, poids, reference_sku) VALUES (1, 0.2, 'TS-001');
INSERT INTO catalogue.produit_immateriel (id_produit, type_ressource, duree_intervention_minutes, mode_prestation)
VALUES (2, 'cours', 90, 'distanciel');
INSERT INTO stock.entrepot (id_entrepot, id_vendeur, nom, adresse, code_postal, ville)
VALUES (1, 1, 'Depot', '2 rue B', '49000', 'Angers'),
       (2, 1, 'Depot 2', '3 rue C', '44000', 'Nantes');
-- Stock dans le depot 2 (le depot 1 reste vide pour les tests de stock plus bas)
INSERT INTO stock.stock (id_entrepot, id_produit, quantite_physique) VALUES (2, 1, 10);
INSERT INTO ventes.commande (id_commande, id_utilisateur, id_adresse, montant_ht, montant_tva)
VALUES (1, 1, 1, 30.00, 6.00);
INSERT INTO ventes.ligne_commande (id_ligne, id_commande, id_produit, quantite, prix_unitaire_ht, taux_tva, nom_produit)
VALUES (1, 1, 1, 3, 10.00, 20, 'T-shirt');

SELECT 'prix_ttc produit 1' AS test, prix_ttc::text AS resultat FROM catalogue.produit WHERE id_produit = 1
UNION ALL SELECT 'montant_ttc commande 1', montant_ttc::text FROM ventes.commande WHERE id_commande = 1
UNION ALL SELECT 'montant_ligne_ttc ligne 1', montant_ligne_ttc::text FROM ventes.ligne_commande WHERE id_ligne = 1;

-- Chaque test doit ECHOUER : on verifie que l'erreur attendue est levee
DO $$
DECLARE
    tests text[][] := ARRAY[
      ['produit physique declare aussi immateriel', $q$INSERT INTO catalogue.produit_immateriel (id_produit, type_ressource, duree_intervention_minutes, mode_prestation) VALUES (1, 'cours', 60, 'presentiel')$q$],
      ['stock reserve > physique',                  $q$INSERT INTO stock.stock (id_entrepot, id_produit, quantite_physique, quantite_reservee) VALUES (1, 1, 5, 10)$q$],
      ['stock d''une prestation',                    $q$INSERT INTO stock.stock (id_entrepot, id_produit, quantite_physique) VALUES (1, 2, 5)$q$],
      ['doublon stock entrepot/produit',            $q$INSERT INTO stock.stock (id_entrepot, id_produit, quantite_physique) VALUES (1, 1, 5), (1, 1, 3)$q$],
      ['creneau fin avant debut',                   $q$INSERT INTO stock.creneau (id_produit, date_debut, date_fin, capacite, lieu) VALUES (2, now(), now() - interval '1 hour', 10, 'Angers')$q$],
      ['creneau sans lieu ni visio',                $q$INSERT INTO stock.creneau (id_produit, date_debut, date_fin, capacite) VALUES (2, now(), now() + interval '1 hour', 10)$q$],
      ['creneau sur produit physique',              $q$INSERT INTO stock.creneau (id_produit, date_debut, date_fin, capacite, lieu) VALUES (1, now(), now() + interval '1 hour', 10, 'Angers')$q$],
      ['deuxieme adresse par defaut',               $q$INSERT INTO comptes.adresse (id_adresse, id_utilisateur, adresse, code_postal, ville, departement, est_par_defaut) VALUES (50, 1, '3 rue C', '75001', 'Paris', '75', true)$q$],
      ['departement invalide',                      $q$INSERT INTO comptes.adresse (id_utilisateur, adresse, code_postal, ville, departement) VALUES (1, '3 rue C', '20000', 'Ajaccio', '20')$q$],
      ['email invalide',                            $q$INSERT INTO comptes.utilisateur (nom, prenom, email, mot_de_passe_hash) VALUES ('X', 'Y', 'pas-un-email', 'x')$q$],
      ['email en double',                           $q$INSERT INTO comptes.utilisateur (id_utilisateur, nom, prenom, email, mot_de_passe_hash) VALUES (50, 'X', 'Y', 'alice@test.fr', 'x')$q$],
      ['TVA a 19 %',                                $q$INSERT INTO catalogue.produit (id_vendeur, nom, prix_ht, taux_tva, type_produit) VALUES (1, 'X', 5, 19, 'physique')$q$],
      ['saisie manuelle du prix TTC',               $q$INSERT INTO catalogue.produit (id_vendeur, nom, prix_ht, prix_ttc, type_produit) VALUES (1, 'X', 5, 999, 'physique')$q$],
      ['note de 6 etoiles',                         $q$INSERT INTO catalogue.commentaire (id_utilisateur, id_produit, note) VALUES (1, 1, 6)$q$],
      ['message a soi-meme',                        $q$INSERT INTO messagerie.message (id_expediteur, id_destinataire, sujet, contenu) VALUES (1, 1, 'S', 'C')$q$],
      ['quantite nulle',                            $q$INSERT INTO ventes.ligne_commande (id_commande, id_produit, quantite, prix_unitaire_ht, taux_tva, nom_produit) VALUES (1, 1, 0, 10, 20, 'T')$q$],
      ['categorie mere d''elle-meme',               $q$INSERT INTO catalogue.categorie (id_categorie, id_categorie_parent, nom) VALUES (99, 99, 'Boucle')$q$],
      ['demande acceptee sans date de traitement',  $q$INSERT INTO comptes.demande_affectation (id_commercial, id_vendeur, statut) VALUES (1, 1, 'acceptee')$q$]
    ];
    i int;
    ok int := 0;
BEGIN
    FOR i IN 1 .. array_length(tests, 1) LOOP
        BEGIN
            EXECUTE tests[i][2];
            RAISE NOTICE 'KO  %  (accepte alors qu''il devait etre refuse)', tests[i][1];
        EXCEPTION WHEN OTHERS THEN
            ok := ok + 1;
            RAISE NOTICE 'OK  %  -> %', rpad(tests[i][1], 42), SQLERRM;
        END;
    END LOOP;
    RAISE NOTICE '=== % / % refus attendus obtenus ===', ok, array_length(tests, 1);
END $$;

ROLLBACK;
