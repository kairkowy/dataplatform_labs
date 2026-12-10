declare
  n number;
begin
  if sys_context('USERENV','CON_NAME') not in ('CDB$ROOT','ORCLPDB2') then
    raise_application_error(-20006,'Run in CDB$ROOT or ORCLPDB2');
  end if;
  -- 루트는 공통 서비스 계정, ORCLPDB2는 서비스 계정과 IBG_POC에 적용한다.
  for target in (select h.column_value host, u.column_value grantee from table(sys.odcivarchar2list(
      'polaris-443.native-iceberg.test','iceberg-native-poc.s3.amazonaws.com','iceberg-native-poc.s3.us-east-1.amazonaws.com')) h
      cross join table(sys.odcivarchar2list('C##CLOUD$SERVICE','IBG_POC')) u
      where u.column_value='C##CLOUD$SERVICE' or sys_context('USERENV','CON_NAME')='ORCLPDB2') loop
    -- HTTP는 Oracle ACE 권한명이다. 실제 요청은 명시한 세 호스트의 HTTPS 443으로 제한한다.
    select count(*) into n from dba_host_aces where host=target.host
      and lower_port=443 and upper_port=443 and principal=target.grantee
      and privilege='HTTP' and grant_type='GRANT' and inverted_principal='NO'
      and start_date is null and end_date is null;
    if n=0 then
      dbms_network_acl_admin.append_host_ace(host=>target.host,lower_port=>443,upper_port=>443,
        ace=>xs$ace_type(privilege_list=>xs$name_list('http'),principal_name=>target.grantee,
                         principal_type=>xs_acl.ptype_db));
    end if;
  end loop;
  commit;
end;
/
