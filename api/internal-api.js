'use strict';
const auth=require('./auth');
const postgrest=require('./postgrest');
async function userIdFromToken(token){
  const session=await auth._internals.authenticateToken({headers:{authorization:`Bearer ${token||''}`}});
  return session.userId;
}
async function rpcAsUser(token,name,args={}){
  const userId=await userIdFromToken(token);
  return (await postgrest.run('POST',`/rest/v1/rpc/${encodeURIComponent(name)}`,userId,args)).data;
}
async function publicRpc(name,args={}){
  return (await postgrest.run('POST',`/rest/v1/rpc/${encodeURIComponent(name)}`,null,args,{}, {roleClaim:'service_role'})).data;
}
module.exports={userIdFromToken,rpcAsUser,publicRpc};
