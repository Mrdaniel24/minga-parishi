'use strict';
const crypto=require('node:crypto');
const fs=require('node:fs/promises');
const path=require('node:path');
const auth=require('./auth');
const postgrest=require('./postgrest');
const ROOT=path.resolve(path.dirname(__dirname),'..','.parokia-storage');
const MIME_EXT=new Map([['image/jpeg','jpg'],['image/png','png'],['image/webp','webp'],['image/heic','heic'],['application/pdf','pdf']]);
const json=(res,status,body)=>{res.statusCode=status;res.setHeader('Content-Type','application/json; charset=utf-8');res.setHeader('Cache-Control','no-store');res.end(body==null?'':JSON.stringify(body));};
function safeKey(bucket,key){
  const decoded=decodeURIComponent(key||'');
  if(!['avatars','payment-proofs'].includes(bucket)||!decoded||decoded.length>300||decoded.includes('\\')||decoded.split('/').some(x=>!x||x==='.'||x==='..'))throw Object.assign(new Error('Njia ya faili si sahihi.'),{status:400});
  return path.resolve(ROOT,bucket,...decoded.split('/'));
}
function signature(bucket,key,expires){return crypto.createHmac('sha256',process.env.WEB_AUTH_SECRET||'').update(`${bucket}\n${key}\n${expires}`).digest('base64url');}
function validSignature(bucket,key,expires,sig){
  if(!process.env.WEB_AUTH_SECRET||Number(expires)<Math.floor(Date.now()/1000)||Number(expires)>Math.floor(Date.now()/1000)+3600)return false;
  const a=Buffer.from(signature(bucket,key,expires)),b=Buffer.from(String(sig||''));
  return a.length===b.length&&crypto.timingSafeEqual(a,b);
}
async function canRead(userId,bucket,key){
  if(bucket==='avatars')return key.split('/')[0]===userId;
  const rows=(await postgrest.run('GET',`/rest/v1/transaction_attachments?select=storage_path&storage_path=eq.${encodeURIComponent(key)}&limit=1`,userId)).data;
  return Array.isArray(rows)&&rows.length>0;
}
module.exports=async(req,res,url)=>{
  try{
    const route=decodeURIComponent(url.pathname.replace(/^\/storage\/v1\//,''));
    const parts=route.split('/');
    if(parts[0]==='object'&&parts[1]==='sign'&&req.method==='POST'){
      const bucket=parts[2],key=parts.slice(3).join('/');
      const session=await auth._internals.authenticateToken(req);
      if(!await canRead(session.userId,bucket,key))return json(res,404,{statusCode:'404',error:'not_found',message:'Object not found'});
      const expires=Math.floor(Date.now()/1000)+Number(url.searchParams.get('expiresIn')||600),sig=signature(bucket,key,expires);
      const signedUrl=`/storage/v1/object/sign/${encodeURIComponent(bucket)}/${key.split('/').map(encodeURIComponent).join('/')}?exp=${expires}&sig=${sig}`;
      return json(res,200,{signedURL:signedUrl,signedUrl});
    }
    if(parts[0]==='object'&&parts[1]==='sign'&&req.method==='GET'){
      const bucket=parts[2],key=parts.slice(3).join('/'),expires=url.searchParams.get('exp'),sig=url.searchParams.get('sig');
      if(!validSignature(bucket,key,expires,sig))return json(res,403,{message:'Kiungo cha faili kimeisha muda.'});
      const file=safeKey(bucket,key),data=await fs.readFile(file);
      res.statusCode=200;res.setHeader('Content-Type',MIME_EXT.has('application/pdf')&&key.endsWith('.pdf')?'application/pdf':key.endsWith('.png')?'image/png':key.endsWith('.webp')?'image/webp':key.endsWith('.heic')?'image/heic':'image/jpeg');
      res.setHeader('Cache-Control','private, max-age=60');return res.end(data);
    }
    if(parts[0]==='object'&&(req.method==='POST'||req.method==='PUT')){
      const bucket=parts[1],key=parts.slice(2).join('/'),file=safeKey(bucket,key),session=await auth._internals.authenticateToken(req);
      const type=String(req.headers['content-type']||'application/octet-stream').split(';')[0].toLowerCase(),raw=Buffer.isBuffer(req.body)?req.body:Buffer.from(req.body||'');
      if(!raw.length||raw.length>10*1024*1024)return json(res,413,{message:'Ukubwa wa faili haukubaliki.'});
      if(bucket==='avatars'){
        if(key.split('/')[0]!==session.userId||!['image/jpeg','image/png','image/webp'].includes(type)||raw.length>3*1024*1024)return json(res,403,{message:'Huruhusiwi kupakia faili hili.'});
      }else{
        const tx=key.split('/')[0];
        const rows=(await postgrest.run('GET',`/rest/v1/finance_transactions?select=id&id=eq.${encodeURIComponent(tx)}&limit=1`,session.userId)).data;
        if(!Array.isArray(rows)||!rows.length||!['application/pdf','image/jpeg','image/png','image/webp','image/heic'].includes(type))return json(res,403,{message:'Huruhusiwi kuambatisha faili hili.'});
      }
      await fs.mkdir(path.dirname(file),{recursive:true});
      const upsert=url.searchParams.get('x-upsert')==='true'||String(req.headers['x-upsert']||'').toLowerCase()==='true';
      if(req.method==='POST'&&!upsert){
        try{await fs.access(file);return json(res,409,{statusCode:'409',error:'Duplicate',message:'Faili lipo tayari.'});}catch{}
      }
      await fs.writeFile(file,raw,{flag:req.method==='PUT'||upsert?'w':'wx'});
      return json(res,200,{Key:`${bucket}/${key}`,Id:`${bucket}/${key}`,path:key,fullPath:`${bucket}/${key}`});
    }
    if(parts[0]==='object'&&req.method==='DELETE'){
      const session=await auth._internals.authenticateToken(req),payload=typeof req.body==='string'?JSON.parse(req.body||'{}'):req.body||{},bucket=parts[1];
      for(const key of payload.prefixes||[]){
        if(bucket==='avatars'&&String(key).split('/')[0]!==session.userId)continue;
        if(bucket==='payment-proofs'&&!await canRead(session.userId,bucket,key))continue;
        await fs.rm(safeKey(bucket,key),{force:true});
      }
      return json(res,200,(payload.prefixes||[]).map(name=>({name})));
    }
    return json(res,404,{message:'Njia ya faili haipatikani.'});
  }catch(error){
    if(error.code==='ENOENT')return json(res,404,{statusCode:'404',error:'not_found',message:'Object not found'});
    console.error('Parokia storage request failed:',String(error.code||error.status||'STORAGE_ERROR'));
    return json(res,error.status||400,{message:error.status?error.message:'Faili halikupatikana kwa sasa.'});
  }
};
