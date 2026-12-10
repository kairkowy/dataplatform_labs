-- SYSDBA 전용. 현재 컨테이너의 SSL_WALLET이 비어 있고 내부 CA 등록을 마친 경우에 실행한다.
SHOW CON_NAME
ALTER DATABASE PROPERTY SET SSL_WALLET = '/home/oracle/wallets/ssl';
-- 루트와 ORCLPDB2 각각에서 적용 결과를 확인한다.
SELECT property_name, property_value FROM database_properties WHERE property_name = 'SSL_WALLET';
