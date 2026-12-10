declare
  current_path varchar2(4000);
begin
  -- 현재 컨테이너에서 HTTPS 인증서 검증에 사용할 Wallet 경로를 확인한다.
  select max(property_value) into current_path from database_properties where property_name='SSL_WALLET';
  if current_path is null then
    execute immediate 'alter database property set SSL_WALLET=' || dbms_assert.enquote_literal('/home/oracle/wallets/ssl');
  -- 다른 Wallet을 사용하는 컨테이너라면 중단한다. 해당 Wallet에 내부 CA를 등록할지 먼저 확인한다.
  elsif rtrim(current_path,'/') <> rtrim('/home/oracle/wallets/ssl','/') then
    raise_application_error(-20002,'Use the current SSL_WALLET directory and import the lab CA there');
  end if;
end;
/
