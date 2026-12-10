declare
  current_path varchar2(4000);
begin
  select max(property_value) into current_path from database_properties where property_name='SSL_WALLET';
  if current_path is null then
    execute immediate 'alter database property set SSL_WALLET=' || dbms_assert.enquote_literal('&&wallet');
  elsif rtrim(current_path,'/') <> rtrim('&&wallet','/') then
    raise_application_error(-20002,'Use the current SSL_WALLET directory and import the lab CA there');
  end if;
end;
/
