// Run production translation routing offline. Stubs capture the effective
// service and transport boundary; no user data or external calls are used.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const load = name => readFileSync(join(__dirname,'../../entry/src/main/ets/services/translate',name+'.ets'),'utf8')
const types = load('TranslateTypes')
const manager = load('TranslateManager')
const code = stripTypeScriptTypes((types.slice(types.indexOf('export class TranslateTask'),types.indexOf('export const TRANSLATE_LANG_AUTO')) +
  manager.slice(manager.indexOf('const DOMAIN:'))).replaceAll('export ',''))
function env() {
  const calls = [], events = [], requests = []
  const values = { primary:'configured', backup:'ok' }
  const services = {}
  for (const id of ['primary','backup','last']) {
    services[id]={id,requiresSecret:id!=='last',translate:async (task,ctx)=>{
      calls.push({id,ctx,task})
      task.result=id+' '+task.raw
    }}
  }
  const prefs = {
    getTranslateService:()=>'primary',getTranslateSourceLang:()=>'auto',getTranslateTargetLang:()=>'zh-CN',
    getTranslateFallbackServiceIds:()=>['primary','backup','backup','last']
  }
  const Manager = Function('PreferencesUtil','TranslateSecretStore','TranslateServiceRegistry','hilog','TranslateHttp','$r',
    code+'\nreturn TranslateManager')(prefs,{getSecret:id=>values[id]||''},
      {getServiceById:id=>services[id]||null},{warn(){}},{request:async spec=>{requests.push(spec)}},name=>name)
  const translate = (opts={})=>Manager.translate('example',{onService:id=>events.push(id),...opts})
  return {Manager,calls,events,values,services,translate,requests}
}
test('missing primary key routes to actual fallback; repaired primary is not masked by cached fallback',async()=>{
  const {Manager,calls,events,values,translate}=env()
  values.primary=''
  assert.equal(await translate(),'backup example')
  assert.equal(Manager.getCachedResult('example'),null)
  assert.equal(Manager.getCachedResult('example','backup'),'backup example')
  await translate()
  assert.equal(calls.length,1)
  values.primary='configured'
  assert.equal(await translate(),'primary example')
  assert.deepEqual(events,['primary','backup','primary','backup','primary'])
})
test('force bypasses cache, and settings invalidation clears old service results',async()=>{
  const {Manager,calls,translate}=env()
  await translate();await translate()
  assert.equal(calls.length,1)
  await translate({force:true})
  assert.equal(calls.length,2)
  Manager.clearCache()
  assert.equal(Manager.getCachedResult('example'),null)
  await translate()
  assert.equal(calls.length,3)
})
test('service probe uses draft values, never cache, other services or persistent settings',async()=>{
  const {calls,events,values,translate,Manager}=env()
  await translate()
  await translate({probe:true,secretOverride:'draft',endpointOverride:'https://example.invalid/',emailOverride:'test@example.invalid'})
  assert.equal(calls[1].ctx.getSecret('primary'),'draft')
  assert.equal(calls[1].ctx.endpointOverride,'https://example.invalid/')
  assert.equal(calls[1].ctx.emailOverride,'test@example.invalid')
  assert.equal(values.primary,'configured')
  await assert.rejects(translate({probe:true,secretOverride:''}),/API key/)
  assert.deepEqual(events,['primary','primary','primary'])
  Manager.clearCache()
  await translate({probe:true})
  assert.equal(Manager.getCachedResult('example'),null)
  await translate({secretOverride:'ignored',endpointOverride:'ignored'})
  assert.equal(calls.at(-1).ctx.getSecret('primary'),'configured')
  assert.equal(calls.at(-1).ctx.endpointOverride,undefined)
})
test('failed or empty providers advance once, late streaming chunks never overwrite the next result',async()=>{
  const {services,events,translate}=env()
  const parts=[]
  let old
  services.primary.translate=async(task,ctx)=>{old=ctx;ctx.onPartial('first');throw Error('unavailable')}
  services.backup.translate=async(task,ctx)=>{old.onPartial('stale');ctx.onPartial('second');task.result='    '}
  assert.equal(await translate({onPartial:x=>parts.push(x)}),'last example')
  old.onPartial('late')
  assert.deepEqual(events,['primary','backup','last'])
  assert.deepEqual(parts,['first','second'])
})
for(const reason of ['configuration','selection']){
  test(reason+' invalidation prevents partials, cache writes, extra HTTP and fallback requests',async()=>{
    const {Manager,services,events,translate,requests}=env()
    const parts=[]
    let current=true
    services.primary.translate=async(task,ctx)=>{
      if(reason==='configuration')Manager.clearCache()
      else current=false
      ctx.onPartial('stale')
      await ctx.http({})
    }
    await assert.rejects(translate({onPartial:x=>parts.push(x),isCurrent:()=>current}),/cancelled/)
    assert.deepEqual(events,['primary'])
    assert.deepEqual(parts,[])
    assert.deepEqual(requests,[])
    assert.equal(Manager.getCachedResult('example'),null)
  })
}
test('distinct targets, source and service identities do not share cache entries',async()=>{
  const {translate,calls}=env()
  await translate()
  await translate({service:'backup'})
  await translate({targetLang:'ja'})
  await translate({sourceLang:'fr'})
  assert.equal(calls.length,4)
})
