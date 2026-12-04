-- ===========================================================================
-- Inclus au début de chaque test (\ir vider_base.sql), juste après BEGIN.
-- Les tests insèrent leurs propres lignes avec des id fixes (1, 2, ...) : ils
-- travaillent donc sur des tables vides. TRUNCATE est transactionnel : le
-- ROLLBACK de fin de test remet toutes les données chargées par 02_data.sql
-- (et les compteurs IDENTITY) exactement comme avant.
-- ===========================================================================
DO $$
BEGIN
    EXECUTE (SELECT 'TRUNCATE ' || string_agg(format('%I.%I', schemaname, tablename), ', ')
                    || ' RESTART IDENTITY CASCADE'
               FROM pg_tables
              WHERE schemaname IN ('comptes', 'catalogue', 'stock', 'ventes', 'livraison', 'messagerie'));
END $$;
