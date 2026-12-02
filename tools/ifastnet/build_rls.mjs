import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const MIGRATIONS = join(ROOT, 'database', 'migrations');
const PATCHES = join(ROOT, 'database', 'patches');
const OUTPUT = join(ROOT, 'database', 'ifastnet_rls.sql');

function splitStatements(source) {
  const out=[]; let start=0,state='normal',tag='';
  for(let i=0;i<source.length;i++){
    const c=source[i],n=source[i+1];
    if(state==='line'){if(c==='\n')state='normal';continue;}
    if(state==='block'){if(c==='*'&&n==='/'){state='normal';i++;}continue;}
    if(state==='single'){if(c==="'"&&n==="'"){i++;continue;}if(c==="'")state='normal';continue;}
    if(state==='double'){if(c==='"'&&n==='"'){i++;continue;}if(c==='"')state='normal';continue;}
    if(state==='dollar'){if(source.startsWith(tag,i)){i+=tag.length-1;state='normal';}continue;}
    if(c==='-'&&n==='-'){state='line';i++;continue;}
    if(c==='/'&&n==='*'){state='block';i++;continue;}
    if(c==="'"){state='single';continue;} if(c==='"'){state='double';continue;}
    if(c==='$'){const m=source.slice(i).match(/^\$[a-zA-Z_0-9]*\$/);if(m){tag=m[0];state='dollar';i+=tag.length-1;continue;}}
    if(c===';'){out.push(source.slice(start,i+1));start=i+1;}
  }
  if(source.slice(start).trim())out.push(source.slice(start)); return out;
}
function codeOf(value){let s=value.trim();while(s.startsWith('--')||s.startsWith('/*')){if(s.startsWith('--'))s=s.replace(/^--[^\n]*(?:\n|$)/,'').trimStart();else s=s.replace(/^\/\*[\s\S]*?\*\//,'').trimStart();}return s;}
function isSecurityStatement(value){
  const s=codeOf(value);
  if(/^(create\s+policy|drop\s+policy|alter\s+table\b[\s\S]*\brow\s+level\s+security|select\s+pg_temp\.pol\s*\()/i.test(s))return true;
  if(/^create\s+(or\s+replace\s+)?function\s+pg_temp\.pol\b/i.test(s))return true;
  if(/^do\s+\$[a-zA-Z_0-9]*\$/i.test(s)&&/row\s+level\s+security/i.test(s))return true;
  return false;
}
const patchNames=['2026-11-27_parish_chat.sql','2026-11-28_private_chat_scopes.sql','2026-11-28_subscriptions_and_entitlements.sql'];
const sources=[
  ...readdirSync(MIGRATIONS).filter(x=>x.endsWith('.sql')&&x!=='20261015_06_reference_seed.sql').sort().map(x=>({name:`migration/${x}`,path:join(MIGRATIONS,x)})),
  ...patchNames.map(x=>({name:`patch/${x}`,path:join(PATCHES,x)})),
];
const selected=[];
for(const source of sources){
  for(const statement of splitStatements(readFileSync(source.path,'utf8').replace(/\r\n/g,'\n'))){
    if(!isSecurityStatement(statement))continue;
    let sql=statement.trim();
    if(/storage\.(?:objects|buckets)/i.test(sql))continue;
    sql=sql.replace(/\bto\s+(?:anon\s*,\s*authenticated|authenticated\s*,\s*anon|anon|authenticated|service_role)\b/gi,'to public');
    selected.push(`-- source: ${source.name}\n${sql}`);
  }
}
const output=`-- PAROKIA_IFASTNET_RLS_V1\n-- PostgreSQL 13 policies adapted to run through a non-owner web DB role.\n-- Supabase roles map to PUBLIC; auth.uid() still scopes each signed-in request.\n${selected.join('\n\n')}\n`;
writeFileSync(OUTPUT,output,'utf8');
console.log(`Wrote ${OUTPUT}; selected=${selected.length}; bytes=${Buffer.byteLength(output,'utf8')}`);
