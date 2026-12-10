declare
  n number;
begin
  for target in (select column_value host from table(sys.odcivarchar2list(
      '&&polaris','&&global_bucket','&&regional_bucket'))) loop
    select count(*) into n from dba_host_aces where host=target.host
      and lower_port=443 and upper_port=443 and principal='&&who'
      and privilege='HTTP' and grant_type='GRANT' and inverted_principal='NO'
      and start_date is null and end_date is null;
    if n=0 then
      dbms_network_acl_admin.append_host_ace(host=>target.host,lower_port=>443,upper_port=>443,
        ace=>xs$ace_type(privilege_list=>xs$name_list('http'),principal_name=>'&&who',
                         principal_type=>xs_acl.ptype_db));
    end if;
  end loop;
  commit;
end;
/
