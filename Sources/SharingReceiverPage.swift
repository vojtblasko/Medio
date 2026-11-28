import Foundation

/// Self-contained receiver: no analytics, external scripts, fonts, or cloud requests.
enum SharingReceiverPage {
    static var html: String {
        """
        <!doctype html><html lang="en"><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <title>Medio</title><style>
        :root{color-scheme:light dark;font:17px -apple-system,BlinkMacSystemFont,sans-serif;background:#111;color:#fff}
        body{max-width:440px;margin:0 auto;padding:48px 24px}h1{font-size:36px;margin-bottom:8px}
        p{line-height:1.5;color:#bbb}input,button{font:inherit;border-radius:16px;padding:16px;box-sizing:border-box;width:100%;margin:8px 0}
        input{background:#242424;color:white;border:1px solid #555;letter-spacing:.25em;text-align:center}
        button{background:#eee;color:#111;border:0;font-weight:600;cursor:pointer}button:disabled{opacity:.45}
        audio{width:100%;margin:20px 0}small{color:#aaa;line-height:1.5;display:block}#title{overflow-wrap:anywhere}
        [hidden]{display:none!important}
        </style><body><h1>Medio</h1><p id="intro"></p>
        <form id="join"><label for="code" id="codeLabel"></label><input id="code" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" autocomplete="off" required><button id="connect"></button></form>
        <section id="player" hidden><h2 id="title"></h2><p id="artist"></p><button id="listen"></button><p id="liveState" role="status"></p><button id="disconnect"></button></section>
        <p id="status" role="status" aria-live="polite"></p><small id="note"></small>
        <script>
        'use strict';
        const translations={
          en:{intro:'Listen together on your Wi-Fi.',code:'Access code',connect:'Connect',listen:'Listen',disconnect:'Disconnect',wrong:'Incorrect code. Please try again.',busy:'Too many attempts. Wait a minute and try again.',ended:'Sharing stopped or the host is unavailable.',ready:'Tap Listen to begin.',wait:'Waiting for a song…',blocked:'Tap Listen to resume playback.',unsupported:'This audio format cannot play in this browser.',note:'Connect your headphones or speaker to this device. Keep this page open. Playback follows Medio, with some delay. Use only audio you have permission to share.'},
          cs:{intro:'Poslouchejte společně přes Wi-Fi.',code:'Přístupový kód',connect:'Připojit',listen:'Poslouchat',disconnect:'Odpojit',wrong:'Nesprávný kód. Zkuste to znovu.',busy:'Příliš mnoho pokusů. Počkejte minutu a zkuste to znovu.',ended:'Sdílení skončilo nebo hostitel není dostupný.',ready:'Začněte klepnutím na Poslouchat.',wait:'Čekání na skladbu…',blocked:'Pokračujte klepnutím na Poslouchat.',unsupported:'Tento zvukový formát nelze v prohlížeči přehrát.',note:'Připojte sluchátka nebo reproduktor k tomuto zařízení. Nechte stránku otevřenou. Přehrávání sleduje Medio s mírným zpožděním. Sdílejte jen zvuk, k jehož sdílení máte oprávnění.'},
          de:{intro:'Gemeinsam über WLAN hören.',code:'Zugangscode',connect:'Verbinden',listen:'Anhören',disconnect:'Trennen',wrong:'Falscher Code. Bitte erneut versuchen.',busy:'Zu viele Versuche. Bitte eine Minute warten.',ended:'Die Freigabe wurde beendet oder das Gerät ist nicht erreichbar.',ready:'Zum Starten auf Anhören tippen.',wait:'Warten auf einen Titel…',blocked:'Zum Fortsetzen auf Anhören tippen.',unsupported:'Dieses Audioformat kann in diesem Browser nicht abgespielt werden.',note:'Kopfhörer oder Lautsprecher mit diesem Gerät verbinden. Diese Seite geöffnet lassen. Die Wiedergabe folgt Medio mit etwas Verzögerung. Nur Audio teilen, für das du die nötigen Rechte hast.'},
          fr:{intro:'Écoutez ensemble sur votre Wi-Fi.',code:'Code d’accès',connect:'Se connecter',listen:'Écouter',disconnect:'Se déconnecter',wrong:'Code incorrect. Réessayez.',busy:'Trop de tentatives. Patientez une minute.',ended:'Le partage est arrêté ou l’appareil hôte est indisponible.',ready:'Touchez Écouter pour commencer.',wait:'En attente d’un morceau…',blocked:'Touchez Écouter pour reprendre.',unsupported:'Ce format audio ne peut pas être lu dans ce navigateur.',note:'Connectez votre casque ou enceinte à cet appareil. Gardez cette page ouverte. La lecture suit Medio avec un léger décalage. Partagez uniquement les fichiers audio que vous êtes autorisé à partager.'}
        };
        translations['fr-ca']={...translations.fr,intro:'Écoutez ensemble sur votre Wi-Fi.',wait:'En attente d’une chanson…',note:'Connectez vos écouteurs ou votre haut-parleur à cet appareil. Gardez cette page ouverte. La lecture suit Medio avec un léger décalage. Partagez uniquement les fichiers audio que vous êtes autorisé à partager.'};
        translations.bg={intro:'Слушайте заедно през Wi-Fi.',code:'Код за достъп',connect:'Свързване',listen:'Слушане',disconnect:'Прекъсване',wrong:'Неправилен код. Опитайте отново.',busy:'Твърде много опити. Изчакайте минута.',ended:'Споделянето е спряно или хостът е недостъпен.',ready:'Натиснете Слушане, за да започнете.',wait:'Изчакване на песен…',blocked:'Натиснете Слушане, за да продължите.',unsupported:'Този аудио формат не се поддържа от браузъра.',note:'Свържете слушалките или тонколоната си с това устройство. Оставете страницата отворена. Възпроизвеждането следва Medio с известно закъснение. Споделяйте само аудио, за което имате разрешение.'};
        translations.sk={intro:'Počúvajte spolu cez Wi-Fi.',code:'Prístupový kód',connect:'Pripojiť',listen:'Počúvať',disconnect:'Odpojiť',wrong:'Nesprávny kód. Skúste to znova.',busy:'Príliš veľa pokusov. Počkajte minútu.',ended:'Zdieľanie sa skončilo alebo hostiteľ nie je dostupný.',ready:'Začnite klepnutím na Počúvať.',wait:'Čaká sa na skladbu…',blocked:'Pokračujte klepnutím na Počúvať.',unsupported:'Tento formát zvuku sa v prehliadači nedá prehrať.',note:'Pripojte slúchadlá alebo reproduktor k tomuto zariadeniu. Nechajte stránku otvorenú. Prehrávanie sleduje Medio s určitým oneskorením. Zdieľajte iba zvuk, na ktorý máte oprávnenie.'};
        const lang=(navigator.languages||[navigator.language]).flatMap(x=>[x.toLowerCase(),x.split('-')[0].toLowerCase()]).find(x=>translations[x])||'en', t=translations[lang];
        document.documentElement.lang=lang;
        const el=id=>document.getElementById(id);
        const language=lang;
        const liveWords={en:['Live audio','Live','Paused in Medio'],cs:['Živý zvuk','Živě','Pozastaveno v Medio'],de:['Live-Audio','Live','In Medio pausiert'],fr:['Audio en direct','En direct','En pause dans Medio'],'fr-ca':['Audio en direct','En direct','En pause dans Medio'],bg:['Аудио на живо','На живо','На пауза в Medio'],sk:['Živý zvuk','Naživo','Pozastavené v Medio']};
        const words=liveWords[language]||liveWords[language.split('-')[0]]||liveWords.en;
        el('intro').textContent=words[0];el('codeLabel').textContent=t.code;el('connect').textContent=t.connect;el('listen').textContent=t.listen;el('disconnect').textContent=t.disconnect;el('note').textContent=t.note;
        let token='',generation=0,latest=null,following=false,context=null,streamEpoch=-1,lastReceived=0,nextStart=null,pumping=false,chunkGeneration=0;
        let sources=new Set(),lastVersion=-1,audioAnchor=null;
        const message=text=>el('status').textContent=text;
        async function request(url,options,timeout,read){
          const controller=new AbortController(),timer=setTimeout(()=>controller.abort(),timeout);
          try{
            const response=await fetch(url,{...options,signal:controller.signal});
            return {ok:response.ok,status:response.status,body:response.ok?await read(response):null};
          }finally{clearTimeout(timer);}
        }
        function flush(){chunkGeneration++;for(const node of sources){try{node.stop();}catch{}node.disconnect();}sources.clear();nextStart=null;audioAnchor=null;}
        function stop(){generation++;flush();token='';latest=null;following=false;streamEpoch=-1;lastVersion=-1;el('player').hidden=true;el('join').hidden=false;if(context)context.suspend().catch(()=>{});}
        el('disconnect').onclick=()=>{stop();message('');};
        el('join').onsubmit=async event=>{
          event.preventDefault();el('connect').disabled=true;
          try{
            const response=await request('/join',{method:'POST',headers:{'Content-Type':'text/plain'},body:el('code').value,cache:'no-store'},8000,response=>response.json());
            if(!response.ok){message(response.status===429?t.busy:t.wrong);return;}
            token=response.body.token;el('code').value='';el('join').hidden=true;el('player').hidden=false;el('listen').hidden=false;message(t.ready);poll(++generation);
          }catch{message(t.ended);}finally{el('connect').disabled=false;}
        };
        el('listen').onclick=async()=>{
          const run=generation;
          try{
            // Safari requires creation/resume directly from a user gesture.
            if(!context)context=new (window.AudioContext||window.webkitAudioContext)({latencyHint:'interactive'});
            await context.resume();
            if(run!==generation||!token)return;
            following=true;el('listen').hidden=true;message('');pump();
          }catch{message(t.blocked);el('listen').hidden=false;}
        };
        function hostPosition(){return latest.position+(latest.playing?(performance.now()-latest.receivedAt)/1000:0);}
        function audioTimeFor(position){
          const wall=performance.now()+(position-hostPosition())*1000;
          const stamp=context.getOutputTimestamp?.();
          if(stamp&&stamp.contextTime>0&&stamp.performanceTime>0)return stamp.contextTime+(wall-stamp.performanceTime)/1000;
          return context.currentTime+(position-hostPosition())-(context.outputLatency||0)-(context.baseLatency||0);
        }
        async function pump(){
          if(pumping||!following||!latest?.playing||!latest.track||!context||context.state!=='running'||performance.now()-lastReceived>650)return;
          pumping=true;
          const run=generation,revision=chunkGeneration,epoch=streamEpoch,track=latest.track;
          try{
            const position=hostPosition();
            if(nextStart===null||nextStart<position-0.5)nextStart=Math.floor(position*2)/2;
            const start=nextStart;
            if(start>position+0.65)return;
            nextStart+=0.5;
            const response=await request('/live/'+encodeURIComponent(track)+'?at='+start+'&epoch='+epoch,{headers:{Authorization:'Bearer '+token},cache:'no-store'},1200,response=>response.arrayBuffer());
            if(!response.ok){if(run===generation&&revision===chunkGeneration)nextStart=null;return;}
            const buffer=await context.decodeAudioData(response.body);
            if(run!==generation||revision!==chunkGeneration||!latest?.playing||performance.now()-lastReceived>650)return;
            const measured=audioTimeFor(start);
            if(!audioAnchor)audioAnchor={position:start,time:measured};
            const desired=audioAnchor.time+start-audioAnchor.position;
            // Keep adjacent buffers sample-contiguous; only reset for material drift.
            if(Math.abs(measured-desired)>0.12){flush();return;}
            const when=Math.max(context.currentTime+0.015,desired),offset=Math.max(0,when-desired);
            if(offset>=buffer.duration)return; // Drop stale audio instead of accumulating latency.
            const node=context.createBufferSource();node.buffer=buffer;node.connect(context.destination);sources.add(node);
            node.onended=()=>{sources.delete(node);node.disconnect();};node.start(when,offset);
          }catch{if(run===generation&&revision===chunkGeneration)nextStart=null;}
          finally{pumping=false;}
        }
        async function poll(run,failures=0){
          if(!token||run!==generation)return;
          try{
            const requestedAt=performance.now();
            const response=await request('/state?after='+lastVersion,{headers:{Authorization:'Bearer '+token},cache:'no-store'},2000,response=>response.json());
            if(run!==generation)return;
            if(!response.ok){stop();message(t.ended);return;}
            const state=response.body;
            const receivedAt=performance.now();
            // Subtract the server's long-poll hold time before estimating one-way delay.
            const transit=Math.max(0,(receivedAt-requestedAt)/1000-(state.heldSeconds||0))/2;
            if(state.playing)state.position+=Math.min(0.25,transit);
            const discontinuity=latest&&state.playing&&Math.abs(hostPosition()-state.position)>0.15;
            if(state.epoch!==streamEpoch||!state.playing||discontinuity)flush();
            state.receivedAt=receivedAt;latest=state;streamEpoch=state.epoch;lastVersion=state.version;lastReceived=receivedAt;
            el('title').textContent=state.title||t.wait;el('artist').textContent=state.artist;
            el('liveState').textContent=state.playing?words[1]:words[2];
            if(!state.track)message(state.message||t.wait);else message(following?'':t.ready);
            pump();
          }catch{
            if(run!==generation)return;
            // Audio must stop until the host's state can be verified again.
            lastReceived=-Infinity;
            flush();
            if(failures<2){setTimeout(()=>poll(run,failures+1),150);return;}
            stop();message(t.ended);return;
          }
          if(run===generation)setTimeout(()=>poll(run),0);
        }
        setInterval(()=>{
          if(following&&performance.now()-lastReceived>650)flush();
          if(context&&context.state!=='running'&&following){flush();following=false;el('listen').hidden=false;message(t.blocked);}
          pump();
        },50);
        document.addEventListener('visibilitychange',()=>{if(document.hidden)flush();});
        window.addEventListener('pagehide',stop);
        const scannedCode=new URLSearchParams(location.hash.slice(1)).get('code');
        if(scannedCode&&/^[0-9]{6}$/.test(scannedCode)){el('code').value=scannedCode;history.replaceState(null,'',location.pathname);el('connect').click();}
        </script></body></html>
        """
    }
}
