'use strict';
const crypto=require('node:crypto');
const fs=require('node:fs');
const path=require('node:path');
const {Client}=require('pg');
const MIGRATIONS=[
  {id:'parokia_ifastnet_auth_v1',file:'ifastnet_auth_setup.sql',marker:'-- PAROKIA_IFASTNET_AUTH_V1'},
  {id:'parokia_ifastnet_auth_guard_v1',file:'ifastnet_auth_guard.sql',marker:'-- PAROKIA_IFASTNET_AUTH_GUARD_V1'},
];
module.exports=async function applyPrivateMigrations(){
  if(!process.env.PGHOST||!process.env.PGDATABASE||!process.env.PGUSER||!process.env.PGPASSWORD)throw new Error('Private PostgreSQL migration connection is not configured.');
  const client=new Client({host:process.env.PGHOST,port:Number(process.env.PGPORT||5432),database:process.env.PGDATABASE,user:process.env.PGUSER,password:process.env.PGPASSWORD,connectionTimeoutMillis:15000,statement_timeout:60000,query_timeout:65000});
  try{
    await client.connect();
    const table=await client.query("select to_regclass('public._parokia_schema_migrations') as name");
    if(!table.rows[0].name)throw new Error('Schema migration ledger is missing.');
    const results=[];
    for(const migration of MIGRATIONS){
      // Keep the runtime migrations beside the Node app so production does not
      // depend on shipping the development-only database/ tree into web root.
      const sql=fs.readFileSync(path.join(__dirname,migration.file),'utf8');
      if(!sql.startsWith(migration.marker))throw new Error(`Migration marker missing: ${migration.id}`);
      const checksum=crypto.createHash('sha256').update(sql).digest('hex');
      await client.query('begin');
      const found=await client.query('select checksum from public._parokia_schema_migrations where id=$1',[migration.id]);
      if(found.rowCount){
        if(found.rows[0].checksum!==checksum)throw new Error(`Installed migration checksum differs: ${migration.id}`);
        await client.query('rollback');results.push({id:migration.id,applied:false});continue;
      }
      await client.query(sql);
      await client.query('insert into public._parokia_schema_migrations(id,checksum) values($1,$2)',[migration.id,checksum]);
      await client.query('commit');results.push({id:migration.id,applied:true});
    }
    return {migrations:results};
  }catch(error){await client.query('rollback').catch(()=>{});throw error;}
  finally{await client.end().catch(()=>{});}
};
