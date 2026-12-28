import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdir, mkdtemp, copyFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { identity, initialize, signIn } from './webbuildr.mjs'

assert.equal(process.env.NODE_ENV, 'test')
const home = await mkdtemp(join(tmpdir(), 'mcatch-signin-'))
const origin = 'https://login.example.org'
const email = 'owner@example.org'
const codes = []
let ctx, relay, service
try {
  ctx = await identity(join(home, 'accounts'))
  await initialize(ctx,email,origin)
  await assert.rejects(initialize(ctx,email,origin))
  const data = join(home,'relay')
  await mkdir(data, { mode: 0o700 })
  await copyFile(join(ctx.home,'webbuildr-link.json'), join(data,'webbuildr-link.json'))
  relay = spawn(process.env.MCATCH_BINARY,['relay','--http','127.0.0.1:0','--data-dir',data],{stdio:['ignore','pipe','pipe']})
  const url = await new Promise((resolve,reject) => {
    const read = line => {
      const address = line.toString().match(/127\.0\.0\.1:\d+/)
      if (address) resolve('http://' + address[0])
    }
    relay.stdout.on('data',read)
    relay.stderr.on('data',read)
    relay.once('exit', () => reject(Error('relay stopped')))
    delay(9000, null, {ref:false}).then(() => reject(Error('relay did not start')))
  })
  service = await signIn(ctx,url,{async send(message){
    assert.equal(message.to,email)
    codes.push(message.data.code)
    return 'delivered'
  }})
  const start = await fetch(url+'/v1/pair',{method:'POST',body:JSON.stringify({name:'<MacBook>',role:'reader',webbuildr:true})})
  const pair = await start.json()
  const next='/signin/?request='+pair.id
  assert.equal(pair.signIn,origin+next)
  const cookies = new Map()
  async function visit(path,status,data,extra) {
    const headers = { host:new URL(origin).host, accept:'text/html',cookie:[...cookies].map(x=>x.join('=')).join('; ') }
    if (data) Object.assign(headers,{origin,'content-type':'application/x-www-form-urlencoded'})
    const reply = await service.fetch(new Request(origin+path,{method:data?'POST':'GET',headers:{...headers,...extra},body:data?new URLSearchParams(data):undefined}))
    assert.equal(reply.status,status,path + ' returned ' + reply.status)
    for(const cookie of reply.headers.getSetCookie()){
      assert.match(cookie,/^__Host-/)
      assert.match(cookie,/; Secure/i)
      const [name,value]=cookie.split(';')[0].split('=')
      cookies.set(name,value)
    }
    return reply
  }
  await visit('/admin',404)
  const login=(await visit(next,302)).headers.get('location')
  assert.equal(login,'/_ve/access?next='+encodeURIComponent(next))
  assert.match(await (await visit(login,200)).text(),/Mailcatcher/)
  await visit('/_ve/access',303,{email:'stranger@example.org',next})
  assert.equal(codes.length,0)
  await visit('/_ve/access',303,{email,next},{origin:'null','sec-fetch-site':'same-origin'})
  assert.equal(codes.length,1)
  const back=await visit('/_ve/access/code',303,{code:codes.pop(),next})
  assert.equal(back.headers.get('location'),next)
  const html=await (await visit(next,200)).text()
  assert.match(html,/&lt;MacBook&gt;/)
  assert.ok(html.includes(pair.code) && !html.includes(pair.secret))
  await visit(next,403,{code:pair.code},{origin:'https://other.example.org'})
  const poll=()=>fetch(url+'/v1/pair/'+pair.id,{headers:{authorization:'Bearer '+pair.secret}})
  assert.equal((await poll()).status,202)
  await visit(next,200,{code:pair.code})
  await visit(next,410,{code:pair.code})
  const {token}=await (await poll()).json()
  const status=await fetch(url+'/v1/status',{headers:{authorization:'Bearer '+token}})
  assert.equal((await status.json()).deviceID,pair.id)
  assert.equal((await poll()).status,404)
  console.log('Webbuildr invite, email code, review, approval and single-use reader grant passed.')
} finally {
  if (relay && relay.exitCode===null) { relay.kill(); await once(relay,'exit') }
  await service?.close()
  await ctx?.db.close()
  await rm(home,{recursive:true,force:true})
}
