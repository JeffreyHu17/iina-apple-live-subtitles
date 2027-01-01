const { test } = require("node:test");
const assert = require("node:assert/strict");
const vm = require("node:vm");
const fs = require("node:fs");

function player(options = {}) {
  const down = {}, up = {}, timers = new Map(), commands = [], events = {};
  const props = {speed:1.5, duration:120, path:"/a film.mkv", "time-pos":0};
  let id = 0;
  const iina = {
    input:{onKeyDown:(k,f)=>down[k]=f,onKeyUp:(k,f)=>up[k]=f,PRIORITY_HIGH:1},
    event:{on:(k,f)=>(events[k] ||= []).push(f)},
    preferences:{get:k=>options[k]}, core:{status:{},osd(){}},
    utils:{resolvePath:p=>p,fileInPath:()=>true,exec:async()=>({status:0})},
    file:{write(){}},console,menu:{item:()=>({}),addItem(){},forceUpdate(){}},
    mpv:{getFlag:()=>false,getString:k=>props[k],getNumber:k=>props[k],
      getNative:()=>[{selected:true,type:"audio","ff-index":2}],
      set:(k,v)=>props[k]=v,command:(k,args)=>commands.push([k,...args])}
  };
  const context = vm.createContext({iina, setInterval(){},
    setTimeout(f,ms){ timers.set(++id,{f,ms}); return id; },clearTimeout:k=>timers.delete(k)});
  const run = code=>vm.runInContext(code,context);
  run(fs.readFileSync("plugin/main.js","utf8"));
  const fire = ms => {
    for (const [k,t] of [...timers]) if (t.ms === ms) {timers.delete(k);t.f();}
  };
  return {run,commands,props,fire,down,up,events};
}

test("tap seeks once, holding restores previous non-unit speed, repeat ignored",()=>{
  const p=player();
  p.down.LEFT();p.up.LEFT();
  assert.deepEqual(p.commands,[["seek","-5","relative"]]);
  p.down.RIGHT();p.down.RIGHT();p.fire(300);
  assert.equal(p.props.speed,3);
  p.up.RIGHT();assert.equal(p.props.speed,1.5);
  p.down.LEFT();p.fire(300);assert.equal(p.props.speed,0.5);
  p.events["iina.window-main.changed"][0]();assert.equal(p.props.speed,1.5);
  assert.equal(p.commands.length,1);
});
test("custom settings and key passthrough",()=>{
  const opts={hold:500,fast:4,skip:10},p=player(opts);
  p.down.RIGHT();p.fire(300);assert.equal(p.props.speed,1.5);
  p.fire(500);assert.equal(p.props.speed,4);
  p.up.RIGHT();opts.arrows=false;
  assert.equal(p.down.RIGHT(),false);
});
test("punctuation, pauses and width split; adjacent cues do not overlap",()=>{
  const p=player({length:8});
  const result=p.run('segmentWords([{text:"你好。",start:0,end:1},{text:"下句",start:1,end:2},{text:"再见",start:3,end:4},{text:"一二三四五六七八",start:4,end:5}])');
  assert.deepEqual(Array.from(result,x=>x.text),["你好。","下句","再见","一二三四五六七八"]);
  assert.equal(result[0].end,1);
});
test("local audio selection, cache timeline, seek, stale events, fallback",()=>{
  const p=player({pace:1,cache:false});
  assert.deepEqual(Array.from(p.run("enabled=true; prepareAhead()")).slice(4),["120","1","0","auto"]);
  p.run('parseHelperLine(JSON.stringify({type:"chunk",index:0,words:[{text:"one",start:1,end:2}]}),0)');
  p.props["time-pos"]=1.5;p.run("updateTimeline()");assert.equal(p.run("lastCaption"),"one");
  p.props["time-pos"]=9;p.run("restartAfterSeek()");assert.equal(p.run("lastCaption"),"");
  p.props["time-pos"]=1.6;p.run("restartAfterSeek()");assert.equal(p.run("lastCaption"),"one");
  p.run('parseHelperLine(\'{"type":"fallback"}\',-1)');assert.ok(p.run("aheadControl"));
  p.run('parseHelperLine(\'{"type":"fallback"}\',0)');assert.equal(p.run("aheadControl"),null);
  p.props.path="https://example.org/a";assert.equal(p.run("prepareAhead().length"),0);
});
test("live updates coalesce and silence clears the visible sentence",()=>{
  const p=player();
  p.run('enabled=true;liveCaption({serial:1,text:"a"});liveCaption({serial:1,text:"abc"})');
  p.fire(130);assert.equal(p.run("lastCaption"),"abc");
  p.fire(2000);assert.equal(p.run("lastCaption"),"");
});
test("SRT timestamps round across minute and hour boundaries",()=>{
  const p=player();
  assert.equal(p.run("srtTime(3599.9999)"),"01:00:00,000");
  assert.equal(p.run("srtTime(61.23)"),"00:01:01,230");
});
test("switching arrows restores the original speed before changing direction",()=>{
  const p=player();
  p.down.RIGHT();p.fire(300);p.down.LEFT();p.up.RIGHT();p.fire(300);
  assert.equal(p.props.speed,0.5);
  p.up.LEFT();assert.equal(p.props.speed,1.5);
});
test("event mailbox acknowledges a whole batch and handles multiple chunks",()=>{
  const p=player();
  p.run(`enabled=true; mailbox="test"; aheadControl="clock";
    file.read=()=>[0,1].map(index=>JSON.stringify({type:"chunk",index,words:[]})).join("\\n");
    file.write=(path,value)=>{if(path==="test")globalThis.ack=value};
    readEvents()`);
  assert.equal(p.run("ack"),"");assert.equal(p.run("chunks.size"),2);
});
