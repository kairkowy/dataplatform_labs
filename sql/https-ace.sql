-- 01-dba.sql이 현재 컨테이너와 대상 계정을 지정한다. 첫 번째 인수가 권한을 받을 계정이다.
-- HTTP는 Oracle 권한명이며, 세 호스트의 TCP 443에만 적용한다. 일치하는 기존 권한은 Oracle이 건너뛴다.
BEGIN
  FOR target IN (
    SELECT column_value AS host FROM TABLE(SYS.ODCIVARCHAR2LIST(
      'polaris-443.native-iceberg.test',
      'iceberg-native-poc.s3.amazonaws.com',
      'iceberg-native-poc.s3.us-east-1.amazonaws.com'))
  ) LOOP
    DBMS_NETWORK_ACL_ADMIN.APPEND_HOST_ACE(
      host       => target.host,
      lower_port => 443,
      upper_port => 443,
      ace        => XS$ACE_TYPE(privilege_list => XS$NAME_LIST('http'),
                                principal_name => '&1',
                                principal_type => XS_ACL.PTYPE_DB));
  END LOOP;
END;
/
COMMIT;
