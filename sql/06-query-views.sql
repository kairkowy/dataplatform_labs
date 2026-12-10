-- DB서버에서 ORCLPDB2의 IBG_POC로 접속한 뒤 실행한다.
SHOW USER
SHOW CON_NAME
SET LINESIZE 160 PAGESIZE 100
COLUMN item_name FORMAT A20
COLUMN status FORMAT A8
-- Iceberg 스냅샷 뷰의 상세 행과 상태별 수량을 조회한다.
SELECT id, item_name, quantity, status FROM v_access_test ORDER BY id;
SELECT status, COUNT(*) AS row_count, SUM(quantity) AS total_quantity
FROM v_access_test GROUP BY status ORDER BY status;
-- 스냅샷 전체와 개별 Parquet 파일을 각각 읽어 건수와 수량을 확인한다.
SELECT 'V_ACCESS_TEST' AS view_name, COUNT(*) AS row_count, SUM(quantity) AS total_quantity FROM v_access_test
UNION ALL
SELECT 'V_ACCESS_FILE', COUNT(*), SUM(quantity) FROM v_access_file;
