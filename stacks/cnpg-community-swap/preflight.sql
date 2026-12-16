-- What must be dealt with before a PostgreSQL 16, 17 or 18 server on a Debian
-- image (CloudNativePG's community image, or Docker's official one) runs on the
-- factory's image of the same major (UBI 9) instead, on the same data. Story D.2; stacks/cnpg-community-swap proves each answer.
--
-- Read-only. Run it as the superuser in EVERY database of the cluster,
-- template1 too, before the swap:
--   psql -X -U postgres -d <database> -At -f preflight.sql
-- One line per finding, kind|object|what to do; no line means nothing to do.
--   blocker  the swap would break this: fix it first, or do not swap (move the
--            database by logical import instead)
--   reindex  sorted by the C library or ICU, which the swap changes: after it,
--            REINDEX, then refresh the collation's recorded version
--   upgrade  harmless to the swap, but stops the later in-place upgrade to 17
--            or 18
WITH
-- The extensions of our image of this server's major; the stack's test fails
-- if this list and the image's pg_available_extensions differ.
ours(name) AS (
  SELECT unnest(string_to_array(
    'amcheck autoinc bloom btree_gin btree_gist citext cube dblink dict_int dict_xsyn earthdistance '
    'file_fdw fuzzystrmatch hstore insert_username intagg intarray isn lo ltree moddatetime '
    'pageinspect pg_buffercache pg_freespacemap pg_prewarm pg_stat_statements pg_surgery pg_trgm pg_visibility '
    'pg_walinspect pgaudit pgcrypto pgrowlocks pgstattuple plpgsql postgres_fdw refint seg sslinfo tablefunc '
    'tcn tsm_system_rows tsm_system_time unaccent uuid-ossp vector xml2', ' '))
  UNION ALL
  SELECT name FROM (VALUES ('adminpack', 0, 16), ('old_snapshot', 0, 16), ('pg_logicalinspect', 18, 99)) v(name, first, last)
  WHERE current_setting('server_version_num')::int / 10000 BETWEEN first AND last
),
preloadable(name) AS (
  VALUES ('auth_delay'), ('auto_explain'), ('passwordcheck'), ('pg_overexplain'), ('pg_prewarm'), ('pg_stat_statements'), ('pgaudit')
),
-- The image has the locales C, POSIX, C.UTF-8 and English (glibc-langpack-en).
locale_ok(pattern) AS (VALUES ('^(C|POSIX)$|^C\.|^en_')),
-- Each collation as it really sorts: "default" is the database's own.
coll AS (
  SELECT c.oid, quote_ident(n.nspname) || '.' || quote_ident(c.collname) AS name,
         CASE WHEN c.collprovider = 'd' THEN d.datlocprovider ELSE c.collprovider END AS provider,
         CASE WHEN c.collprovider = 'd' THEN d.datcollate ELSE c.collcollate END AS libc_locale
  FROM pg_collation c
  JOIN pg_namespace n ON n.oid = c.collnamespace
  CROSS JOIN (SELECT * FROM pg_database WHERE datname = current_database()) d
),
changes AS (
  SELECT * FROM coll WHERE provider = 'i' OR (provider = 'c' AND libc_locale NOT IN ('C', 'POSIX'))
)
SELECT 'blocker', 'extension ' || extname, 'not in our image: drop it, or do not swap'
FROM pg_extension WHERE extname NOT IN (SELECT name FROM ours)
UNION ALL
SELECT 'blocker', 'preloaded library ' || lib, 'not in our image: PostgreSQL would not start; remove it from the Cluster'
FROM (SELECT trim(both ' "' from unnest(string_to_array(current_setting('shared_preload_libraries'), ','))) AS lib) l
WHERE lib <> '' AND lib NOT IN (SELECT name FROM preloadable)
UNION ALL
SELECT 'blocker', 'database ' || datname || ' (' || datcollate || ', ' || datctype || ')',
       'locale not in our image: the database could not be opened; move it by logical import'
FROM pg_database, locale_ok WHERE datcollate !~ pattern OR datctype !~ pattern
UNION ALL
SELECT DISTINCT 'blocker', 'column ' || a.attrelid::regclass || '.' || quote_ident(a.attname) || ' (' || coll.name || ')',
       'collation''s locale not in our image: sorting by it would fail; change the column''s collation'
FROM pg_attribute a
JOIN pg_class r ON r.oid = a.attrelid AND r.relkind IN ('r', 'p', 'm', 'f')
JOIN coll ON coll.oid = a.attcollation
CROSS JOIN locale_ok
WHERE coll.provider = 'c' AND a.attcollation <> 100 AND coll.libc_locale !~ pattern
  AND r.relnamespace <> 'pg_catalog'::regnamespace AND NOT a.attisdropped
UNION ALL
SELECT DISTINCT 'reindex', 'index ' || i.indexrelid::regclass || ' (' || changes.name || ')',
       'REINDEX INDEX CONCURRENTLY, then ALTER COLLATION or DATABASE ... REFRESH COLLATION VERSION'
FROM pg_index i
JOIN pg_class r ON r.oid = i.indexrelid AND r.relkind = 'i'
CROSS JOIN LATERAL unnest(i.indcollation::oid[]) AS used(oid)
JOIN changes ON changes.oid = used.oid
UNION ALL
SELECT DISTINCT 'blocker', 'partitioned table ' || p.partrelid::regclass || ' (' || changes.name || ')',
       'range bounds sort by a collation that changes: rows could be in the wrong partition; move it by logical import'
FROM pg_partitioned_table p
CROSS JOIN LATERAL unnest(p.partcollation::oid[]) AS used(oid)
JOIN changes ON changes.oid = used.oid
WHERE p.partstrat = 'r'
UNION ALL
SELECT 'upgrade', 'extension ' || extname, 'removed in PostgreSQL 17: DROP EXTENSION before upgrading'
FROM pg_extension WHERE extname IN ('adminpack', 'old_snapshot')
ORDER BY 1, 2;
