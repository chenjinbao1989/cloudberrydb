--
-- Queries that lead to hanging (not dead lock) when we don't handle synchronization properly in shared scan
-- Queries that lead to wrong result when we don't finish executing the subtree below the shared scan being squelched.
--

CREATE SCHEMA shared_scan;

SET search_path = shared_scan;

CREATE TABLE foo (a int, b int);
CREATE TABLE bar (c int, d int);
CREATE TABLE jazz(e int, f int);

INSERT INTO foo values (1, 2);
INSERT INTO bar SELECT i, i from generate_series(1, 100)i;
INSERT INTO jazz VALUES (2, 2), (3, 3);

ANALYZE foo;
ANALYZE bar;
ANALYZE jazz;

SELECT $query$
SELECT * FROM
        (
        WITH cte AS (SELECT * FROM foo)
        SELECT * FROM (SELECT * FROM cte UNION ALL SELECT * FROM cte)
        AS X
        JOIN bar ON b = c
        ) AS XY
        JOIN jazz on c = e AND b = f;
$query$ AS qry \gset

-- We are very particular about this plan shape and data distribution with ORCA:
-- 1. `jazz` has to be the inner table of the outer HASH JOIN, so that on a
-- segment which has zero tuples in `jazz`, the Sequence node that contains the
-- Shared Scan will be squelched on that segment. If `jazz` is not on the inner
-- side, the above mentioned "hang" scenario will not be covered.
-- 2. The Shared Scan producer has to be on a different slice from consumers,
-- and some tuples coming out of the Share Scan producer on one segments are
-- redistributed to a different segment over Motion. If not, the above mentioned
-- "wrong result" scenario will not be covered.
EXPLAIN (COSTS OFF)
:qry ;

SET statement_timeout = '15s';

:qry ;

RESET statement_timeout;

SELECT COUNT(*)
FROM (SELECT *,
        (
        WITH cte AS (SELECT * FROM jazz WHERE jazz.e = bar.c)
        SELECT 1 FROM cte c1, cte c2
        )
      FROM bar) as s;

CREATE TABLE t1 (a int, b int);
CREATE TABLE t2 (a int);

-- ORCA plan contains a Shared Scan producer with a unsorted Motion below it
EXPLAIN (COSTS OFF)
WITH cte AS (SELECT * FROM t1 WHERE random() < 0.1 LIMIT 10) SELECT a, 1, 1 FROM cte JOIN t2 USING (a);
-- This functions returns one more column than expected.
CREATE OR REPLACE FUNCTION col_mismatch_func1() RETURNS TABLE (field1 int, field2 int)
LANGUAGE 'plpgsql' VOLATILE STRICT AS
$$
DECLARE
   v_qry text;
BEGIN
   v_qry := 'WITH cte AS (SELECT * FROM t1 WHERE random() < 0.1 LIMIT 10) SELECT a, 1 , 1 FROM cte JOIN t2 USING (a)';
  RETURN QUERY EXECUTE v_qry;
END
$$;

-- This should only ERROR and should not SIGSEGV
SELECT col_mismatch_func1();

-- ORCA plan contains a Shared Scan producer with a sorted Motion below it
EXPLAIN (COSTS OFF)
WITH cte AS (SELECT * FROM t1 WHERE random() < 0.1 ORDER BY b LIMIT 10) SELECT a, 1, 1 FROM cte JOIN t2 USING (a);
--- This functions returns one more column than expected.
CREATE OR REPLACE FUNCTION col_mismatch_func2() RETURNS TABLE (field1 int, field2 int)
    LANGUAGE 'plpgsql' VOLATILE STRICT AS
$$
DECLARE
    v_qry text;
BEGIN
    v_qry := 'WITH cte AS (SELECT * FROM t1 WHERE random() < 0.1 ORDER BY b LIMIT 10) SELECT a, 1 , 1 FROM cte JOIN t2 USING (a)';
    RETURN QUERY EXECUTE v_qry;
END
$$;

-- This should only ERROR and should not SIGSEGV
SELECT col_mismatch_func2();

-- https://github.com/greenplum-db/gpdb/issues/12701
-- Disable cte sharing in subquery
drop table if exists pk_list;
create table pk_list (id int, schema_name varchar, table_name varchar) distributed by (id);
drop table if exists calender;
create table calender (id int, data_hour timestamp) distributed by (id);

explain (costs off)
with
	tbls as (select distinct schema_name, table_name as table_nm from pk_list),
	tbls_daily_report_23 as (select unnest(string_to_array('mart_cm.card' ,',')) as table_nm_23),
	tbls_w_onl_actl_data as (select unnest(string_to_array('mart_cm.cont_resp,mart_cm.card', ',')) as table_nm_onl_act)
select  data_hour, stat.schema_name as schema_nm, dt.table_nm
from (
	select * from calender c
	cross join tbls
) dt
inner join (
	select tbls.schema_name, tbls.table_nm as table_name
	from tbls tbls
) stat on dt.table_nm = stat.table_name
where
	(data_hour = date_trunc('day',data_hour) and stat.schema_name || '.' ||stat.table_name not in (select table_nm_23 from tbls_daily_report_23))
	and (stat.schema_name || '.' ||stat.table_name not in (select table_nm_onl_act from tbls_w_onl_actl_data))
	or (stat.schema_name || '.' ||stat.table_name in (select table_nm_onl_act from tbls_w_onl_actl_data));

-- ORCA should fallback when a CTE over a replicated table is referenced
-- from multiple scalar subqueries.
-- ss_t1 needs enough rows (40000) to push ORCA to the cross-slice plan;
-- with fewer rows the bug does not manifest and the test would silently
-- pass even without the fix.
-- start_ignore
DROP TABLE IF EXISTS ss_t1, ss_t2;
-- end_ignore
CREATE TABLE ss_t1 AS
  SELECT generate_series(1, 40000) id
  DISTRIBUTED BY (id);
CREATE TABLE ss_t2 AS
  SELECT * FROM (VALUES (1, 10), (2, 20)) AS v(id, v)
  DISTRIBUTED REPLICATED;
ANALYZE ss_t1;
ANALYZE ss_t2;

SET statement_timeout = '15s';
WITH
    cte1 AS (SELECT v FROM ss_t2 WHERE id = 1),
    cte2 AS (SELECT v FROM ss_t2 WHERE id = 2)
  SELECT (SELECT v FROM cte1) + (SELECT v FROM cte2) +
         (SELECT v FROM cte1) + (SELECT v FROM cte2) AS result
  FROM ss_t1
  LIMIT 1;
RESET statement_timeout;
DROP TABLE ss_t1, ss_t2;

-- A Shared Scan below a Partition Selector must be processed like any other
-- Shared Scan. PartitionSelector used to be missed by is_plan_node(), so the
-- shared input walker didn't descend into its subtree, and executing the
-- query failed with "cannot execute alien Share Input Scan".
CREATE TABLE ss_pt (a int, b int) DISTRIBUTED BY (a)
  PARTITION BY RANGE (b) (START (0) END (10) EVERY (1));
CREATE TABLE ss_t (a int, b int) DISTRIBUTED BY (a);
INSERT INTO ss_pt SELECT i, i % 10 FROM generate_series(1, 1000) i;
INSERT INTO ss_t SELECT i, i % 3 FROM generate_series(1, 30) i;
ANALYZE ss_pt;
ANALYZE ss_t;

SET optimizer = off;
SET gp_cte_sharing = on;
EXPLAIN (COSTS OFF)
WITH c AS (SELECT a, b FROM ss_t WHERE a < 20)
SELECT count(*) FROM ss_pt JOIN c ON ss_pt.b = c.b
UNION ALL
SELECT count(*) FROM c;
WITH c AS (SELECT a, b FROM ss_t WHERE a < 20)
SELECT count(*) FROM ss_pt JOIN c ON ss_pt.b = c.b
UNION ALL
SELECT count(*) FROM c
ORDER BY 1;
RESET gp_cte_sharing;
RESET optimizer;
DROP TABLE ss_pt, ss_t;

-- A Result whose one-time filter is false doesn't read the plan below it. If
-- there is a Shared Scan in it, that still has to notify the slice computing
-- its rows, which waited forever otherwise, or compute them if that is done
-- in the same slice, or the query failed with "Interconnect is down
-- unexpectedly".
CREATE TABLE ss_r (id int, a int, b int) DISTRIBUTED BY (id);
CREATE TABLE ss_f (a int) DISTRIBUTED BY (a);
INSERT INTO ss_r SELECT i, i % 7, i % 5 FROM generate_series(1, 100) i;
INSERT INTO ss_f SELECT generate_series(1, 5);
ANALYZE ss_r;
ANALYZE ss_f;

SET optimizer = off;
SET gp_cte_sharing = on;
SET statement_timeout = '30s';
-- The rows are computed in another slice than the Result's
EXPLAIN (COSTS OFF)
WITH c AS (SELECT id, a, b FROM ss_r)
SELECT * FROM c x, c y WHERE (SELECT max(a) FROM ss_f) = 99;
WITH c AS (SELECT id, a, b FROM ss_r)
SELECT * FROM c x, c y WHERE (SELECT max(a) FROM ss_f) = 99;
-- They are computed in the slice of the Result, below a Materialize
EXPLAIN (COSTS OFF)
WITH c AS (SELECT a, b, count(*) n FROM ss_r GROUP BY a, b)
SELECT * FROM c x JOIN c y ON x.a = y.a
WHERE x.a + x.b < 7 AND x.a = 2 AND y.b = 3 AND y.b = (SELECT max(a) - 3 FROM ss_f);
WITH c AS (SELECT a, b, count(*) n FROM ss_r GROUP BY a, b)
SELECT * FROM c x JOIN c y ON x.a = y.a
WHERE x.a + x.b < 7 AND x.a = 2 AND y.b = 3 AND y.b = (SELECT max(a) - 3 FROM ss_f);
-- The same, but with the filter true
WITH c AS (SELECT a, b, count(*) n FROM ss_r GROUP BY a, b)
SELECT * FROM c x JOIN c y ON x.a = y.a
WHERE x.a + x.b < 7 AND x.a = 2 AND y.b = 3 AND y.b = (SELECT max(a) - 2 FROM ss_f);
RESET statement_timeout;
RESET gp_cte_sharing;
RESET optimizer;
DROP TABLE ss_r, ss_f;
