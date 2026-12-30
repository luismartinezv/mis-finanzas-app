// Capa de datos: copia local, cola de cambios sin conexión y sincronización con Supabase.
window.Nube=(()=>{
const F=window.NUBE,K='mf1-';
// La sesión se guarda por duplicado: iOS puede perder lo último escrito en localStorage si cierra la app de golpe.
const caja=(modo,f)=>new Promise(ok=>{try{const a=indexedDB.open(K+'copia',1);a.onupgradeneeded=()=>a.result.createObjectStore('s');a.onerror=()=>ok(null);a.onsuccess=()=>{const d=a.result,t=d.transaction('s',modo),q=f(t.objectStore('s'));t.oncomplete=()=>{d.close();ok(q.result??null)};t.onerror=t.onabort=()=>{d.close();ok(null)}}}catch{ok(null)}});
const copiaPon=(k,v)=>caja('readwrite',s=>s.put(v,k)),copiaQuita=k=>caja('readwrite',s=>s.delete(k));
const local=(f,...a)=>{try{return localStorage[f](...a)}catch{return null}};
const almacen={async getItem(k){const v=local('getItem',k);if(v!=null)return v;const c=await caja('readonly',s=>s.get(k));if(c!=null)local('setItem',k,c);return c},
 async setItem(k,v){local('setItem',k,v);await copiaPon(k,v)},async removeItem(k){local('removeItem',k);await copiaQuita(k)}};
const cli=supabase.createClient(F.url,F.key,{auth:{persistSession:true,autoRefreshToken:true,storageKey:K+'sesion',storage:almacen}});
const iosSinInstalar=/iPhone|iPad|iPod/.test(navigator.userAgent)&&!navigator.standalone;
const clon=x=>x===undefined?undefined:JSON.parse(JSON.stringify(x)),esO=x=>x&&typeof x==='object'&&!Array.isArray(x);
const funde=(a,b)=>{if(!esO(a)||!esO(b))return clon(b);const r={...a};for(const k in b)r[k]=funde(a[k],b[k]);return r};
const lee=(k,d)=>{try{return JSON.parse(localStorage.getItem(K+k))??d}catch{return d}},pon=(k,v)=>localStorage.setItem(K+k,JSON.stringify(v));
let uid=null,base={},seq=0,cola=[],pagos=[],vivo=false,red=true,subiendo=null,bajando=null,otra=false,canal=null,reloj=0,intento=0,avisaFallo=()=>{},avisaEstado=()=>{};
const oyen=[];
const aplica=(b,o)=>{if(o.op==='pago')return;const c=b[o.col]=b[o.col]||{};if(o.op==='borrar')delete c[o.id];else c[o.id]=o.op==='merge'&&c[o.id]?funde(c[o.id],o.data):clon(o.data)};
const vista=col=>{const v={[col]:{...(base[col]||{})}};for(const o of cola)if(o.col===col)aplica(v,o);return v[col]};
const verPagos=()=>{const q=new Set(cola.filter(o=>o.op==='pago').map(o=>o.id));return pagos.filter(p=>!q.has(p.id))};
const foto=l=>{if(!vivo)return;if(l.col==='pagos')l.f({docs:verPagos().map(p=>({id:p.id,data:()=>({...p})})),metadata:{fromCache:false}});
 else if(l.id){const d=vista(l.col)[l.id];l.f({exists:!!d,data:()=>clon(d),metadata:{fromCache:false}})}
 else l.f({docs:Object.entries(vista(l.col)).map(([id,d])=>({id,data:()=>clon(d)})),metadata:{fromCache:false}})};
const emite=col=>oyen.forEach(l=>(!col||l.col===col)&&foto(l));
const estado=()=>avisaEstado(!red?'Sin conexión'+(cola.length?` · ${cola.length} ${cola.length>1?'cambios':'cambio'} por subir`:''):cola.length?'Subiendo…':'Sincronizado',red);
const guardaCache=()=>{try{pon('cache',{uid,seq,base})}catch{}};
// sin código de Postgres = no ha llegado al servidor; 401 y 5xx también se reintentan
const temporal=(e,st)=>!e.code||!st||st===401||st===408||st===429||st>=500||/^PGRST30/.test(e.code);
const reintenta=()=>{red=false;estado();clearTimeout(reloj);reloj=setTimeout(sincroniza,Math.min(60000,2000*2**intento++))};
const bien=()=>{red=true;intento=0};

const manda=async l=>{const{error,status}=await cli.rpc('guardar',{ops:l.map(({op,col,id,data})=>({op,col,id,data}))});return error?{error,status}:null};
const sube=()=>subiendo||(subiendo=(async()=>{await null;try{while(cola.length){let l=cola.slice(0,200),r=await manda(l);
 if(r&&!temporal(r.error,r.status)&&l.length>1){l=l.slice(0,1);r=await manda(l)}
 if(r){if(temporal(r.error,r.status)){reintenta();return false}avisaFallo(l[0],r.error)}else l.forEach(o=>aplica(base,o));
 if(!r)pagos=pagos.filter(p=>!l.some(o=>o.op==='pago'&&o.id===p.id));
 cola.splice(0,l.length);pon('cola',cola);guardaCache();if(r)emite()}
 return true}catch{reintenta();return false}finally{subiendo=null}})());
const baja=()=>{if(bajando){otra=true;return bajando}return bajando=(async()=>{try{do{otra=false;let toca=!vivo;for(;;){const{data,error}=await cli.from('docs').select('col,id,data,borrado,seq').gt('seq',seq).order('seq').limit(1000);if(error)throw error;
 for(const d of data){const c=base[d.col]=base[d.col]||{};if(d.borrado)delete c[d.id];else c[d.id]=d.data;seq=d.seq;toca=true}if(data.length<1000)break}
 const p=await cli.from('pagos').select('id,comercio,importe,tarjeta,recibido,tipo,origen,texto').eq('estado','pendiente').order('recibido');if(p.error)throw p.error;
 if(JSON.stringify(p.data)!==JSON.stringify(pagos)){pagos=p.data;toca=true}
 if(toca){vivo=true;guardaCache();emite()}}while(otra);bien();return true}catch{reintenta();return false}finally{bajando=null}})()};
async function sincroniza(){if(!uid)return;if(await sube()&&await baja()&&!cola.length)bien();estado()}
let pr=0;const pronto=()=>{clearTimeout(pr);pr=setTimeout(sincroniza,120)};

const mete=o=>{cola.push(o);try{pon('cola',cola)}catch(e){cola.pop();return Promise.reject(e)}emite(o.col);if(o.op==='pago')emite('pagos');estado();sincroniza();return Promise.resolve()};
const oye=l=>{oyen.push(l);setTimeout(()=>foto(l))};
const db={
 doc:p=>{const[col,id]=p.split('/');return{set:d=>mete({op:'set',col,id,data:clon(d)}),update:d=>mete({op:'merge',col,id,data:clon(d)}),delete:()=>mete({op:'borrar',col,id}),onSnapshot:f=>oye({col,id,f})}},
 collection:col=>({onSnapshot:f=>oye({col,f})}),
 pago:(id,e)=>mete({op:'pago',id,data:e}),
 async codigo(){const a='ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789',c=Array.from(crypto.getRandomValues(new Uint32Array(32)),n=>a[n%a.length]).join('');const{error}=await cli.rpc('codigo_pon',{p_codigo:c});if(error)throw error;return{codigo:c,url:F.url+'/rest/v1/rpc/pago_nuevo',clave:F.key}},
 async prueba(c){const{error}=await cli.rpc('pago_nuevo',{codigo:c,comercio:'Prueba',importe:'1,00 €',tarjeta:'Prueba'});if(error)throw error;pronto()},
 async salir(){if(cola.length&&!await sube())throw Error('cola');await cli.auth.signOut({scope:'local'});await copiaQuita(K+'sesion');for(const k of Object.keys(localStorage))if(k.startsWith(K))localStorage.removeItem(k);location.reload()}};
const guardaArchivo={async save({filename,data}){const f=new File([data],filename,{type:filename.endsWith('csv')?'text/csv':'application/json'});
 if(matchMedia('(pointer:coarse)').matches&&navigator.canShare?.({files:[f]})){try{await navigator.share({files:[f]});return}catch(e){if(e.name==='AbortError')throw{code:'declined'}}}
 const a=document.createElement('a');a.href=URL.createObjectURL(f);a.download=filename;a.click();setTimeout(()=>URL.revokeObjectURL(a.href),9000)}};

const entra=u=>{uid=u;pon('uid',u);const c=lee('cache');if(c?.uid===u){base=c.base;seq=c.seq;vivo=true}cola=lee('cola',[]);
 canal=cli.channel('yo');for(const table of['docs','pagos'])canal.on('postgres_changes',{event:'*',schema:'public',table,filter:'user_id=eq.'+u},pronto);
 canal.subscribe(s=>s==='SUBSCRIBED'&&pronto());sincroniza();
 addEventListener('online',()=>{intento=0;pronto()});addEventListener('offline',()=>{red=false;estado()});
 document.addEventListener('visibilitychange',()=>{if(!document.hidden){intento=0;pronto()}});setInterval(()=>document.hidden||sincroniza(),60000)};
const login=()=>new Promise(ok=>{document.body.classList.add('fuera');const m=document.querySelector('#main');document.querySelector('#cab').innerHTML='<h1 class="saldo">Mis finanzas</h1><small>Entra con tu cuenta</small>';
 m.innerHTML=(iosSinInstalar?'<section class="card aviso"><h2>Instálala antes de entrar</h2><p>En el iPhone, el navegador y el icono guardan la sesión por separado. Pulsa Compartir → <b>Añadir a pantalla de inicio</b>, abre el icono y entra desde allí: así solo te la pedirá una vez.</p></section>':'')+'<form class="card" id="ent"><label class="c">Correo<input id="e-cor" type="email" autocomplete="username" required></label><label class="c">Contraseña<input id="e-con" type="password" autocomplete="current-password" required></label><p id="e-err" class="mal" role="alert"></p><button class="btn p">Entrar</button></form>';
 m.querySelector('form').addEventListener('submit',async e=>{e.preventDefault();const b=e.target.querySelector('button'),x=document.querySelector('#e-err');b.disabled=true;x.textContent='';
 const{data,error}=await cli.auth.signInWithPassword({email:document.querySelector('#e-cor').value.trim(),password:document.querySelector('#e-con').value});b.disabled=false;
 if(error){x.textContent=error.status===400?'El correo o la contraseña no son correctos.':'No se ha podido entrar. Comprueba la conexión.';return}
 document.body.classList.remove('fuera');m.innerHTML='<div class="card vacio">Descargando tus datos…</div>';ok(data.user.id)})});
return{async arranca({iniciar,fallo,alEstado}){avisaFallo=fallo;avisaEstado=alEstado;const{data,error}=await cli.auth.getSession();let u=data?.session?.user?.id;
 if(!u&&(error?.name==='AuthRetryableFetchError'||!navigator.onLine)&&lee('cache')?.uid===lee('uid','-'))u=lee('uid');
 if(!u)u=await login();navigator.storage?.persist?.().catch(()=>{});{const v=local('getItem',K+'sesion');if(v)copiaPon(K+'sesion',v)}iniciar(db,guardaArchivo);entra(u);
 cli.auth.onAuthStateChange(e=>{if(e==='SIGNED_OUT'&&navigator.onLine)setTimeout(()=>location.reload(),300)})}}
})();
