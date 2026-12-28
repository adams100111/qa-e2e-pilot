// The local page for the live suite. Prints its port.
const page = `<!doctype html><html lang=en><title>Live</title><h1>Live</h1>
<p style="color:#bbb;background:#fff">Hard to read text</p>
<form><label>Name <input id=name name=name></label><label>Password <input id=pw type=password></label>
<label>Kind <select id=kind><option value=a>Ant<option value=b>Bee</select></label><input id=up type=file></form>
<div id=card draggable=true style="width:80px;height:40px;background:#ddd">card</div><div id=zone style="width:200px;height:80px;border:1px solid">zone</div>
<p id=out></p><p id=load>Loading</p><button id=later>Later</button><button id=ask>Ask</button><button id=open>Open</button><button type=button>Delete</button>
<div id=dlg role=dialog aria-modal=true aria-label=Edit style="display:none;position:fixed;top:20px;left:20px;background:#fff;z-index:9">Edit <button>Close</button></div>
<div style="height:2500px"></div><script>
const $=(s)=>document.querySelector(s);$('#later').onclick=()=>setTimeout(()=>$('#load').textContent='ready',400);
$('#ask').onclick=()=>$('#out').textContent=prompt('Name?');$('#open').onclick=()=>$('#dlg').style.display='block';
$('#card').ondragstart=(e)=>e.dataTransfer.setData('text/plain','card');$('#zone').ondragover=(e)=>e.preventDefault();
$('#zone').ondrop=(e)=>{e.preventDefault();$('#out').textContent=e.dataTransfer.files.length?'file '+e.dataTransfer.files[0].name:'dropped '+e.dataTransfer.getData('text/plain')};</script>`;
const s = require('http').createServer((q, r) => { if (q.url === '/fail') r.statusCode = 503; r.setHeader('content-type', 'text/html'); r.end(page); }).listen(0, '127.0.0.1', () => console.log(s.address().port));
