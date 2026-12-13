/* Host-managed knowledge imports. Extraction stays in the browser except public link fetching. */
(() => {
  const escape = value => String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'})[c]);
  const scripts = new Map();
  const drafts = new Map();
  let config, importWorkspace, importKind = 'text', busy = false, readerWorker = null;
  const html = `<dialog id="knowledge-dialog" class="rule-dialog knowledge-dialog" aria-labelledby="knowledge-import-title"><form id="knowledge-import-form">
    <h2 id="knowledge-import-title">Add event information</h2><p class="scan-note">Extracted text is saved for review. Publish it when it is ready for attendee answers.</p>
    <div id="knowledge-text-fields"><label class="field-label" for="knowledge-title">Source title</label><input id="knowledge-title" maxlength="200" placeholder="Event schedule"><label class="field-label" for="knowledge-text">Paste information</label><textarea id="knowledge-text" rows="10" maxlength="100000" placeholder="Paste schedules, instructions, policies, or any event details…"></textarea></div>
    <div id="knowledge-link-fields" hidden><label class="field-label" for="knowledge-links">Public links, one per line</label><textarea id="knowledge-links" rows="7" placeholder="https://example.com/event-info"></textarea><p class="scan-note">Add up to 10 public website, Google Doc, PDF, or Word links. Private pages and sites that require sign-in cannot be read.</p></div>
    <div id="knowledge-file-fields" hidden><label class="field-label" for="knowledge-files">Choose files</label><input id="knowledge-files" type="file" multiple><p id="knowledge-file-hint" class="scan-note"></p></div>
    <pre id="knowledge-progress" role="status" aria-live="polite"></pre><p id="knowledge-import-error" role="alert"></p>
    <div class="form-bottom"><button type="button" class="secondary-button" id="close-knowledge">Cancel</button><button class="primary-button" id="import-knowledge">Import for review</button></div>
  </form></dialog>`;
  document.body.insertAdjacentHTML('beforeend',html);
  const dialog = document.querySelector('#knowledge-dialog');
  const progress = value => { document.querySelector('#knowledge-progress').textContent = value; };
  function loadScript(path) {
    if (!scripts.has(path)) scripts.set(path,new Promise((resolve,reject)=>{
      const script=document.createElement('script');script.src=path;script.onload=resolve;
      script.onerror=()=>{scripts.delete(path);script.remove();reject(new Error('Could not load the file reader. Check your connection and try again.'));};document.head.appendChild(script);
    }));
    return scripts.get(path);
  }
  async function worker() {
    if (!readerWorker) {
      await loadScript('vendor/tesseract.min.js');
      readerWorker = await Tesseract.createWorker('eng',1,{workerPath:new URL('vendor/tesseract-worker.min.js',document.baseURI).href,
        logger:message=>{if(message.status)progress(`${message.status} ${Math.round((message.progress || 0)*100)}%`);}});
    }
    return readerWorker;
  }
  async function ocr(image) {
    const recognizer=await worker();
    const result=await recognizer.recognize(image);
    return result.data.text;
  }
  async function documentText(bytes, format, name) {
    if (format === 'pdf') {
      const pdfjs=await import(new URL('vendor/pdf.mjs',document.baseURI).href);
      pdfjs.GlobalWorkerOptions.workerSrc=new URL('vendor/pdf.worker.mjs',document.baseURI).href;
      const task=pdfjs.getDocument({data:bytes,isEvalSupported:false});
      const pdf=await task.promise;
      try {
        if(pdf.numPages>50)throw new Error(`${name}: please upload 50 pages or fewer.`);
        const pages=[];
        for(let i=1;i<=pdf.numPages;i++) {
          progress(`Reading ${name}: page ${i} of ${pdf.numPages}`);
          const page=await pdf.getPage(i);const words=await page.getTextContent();
          let text=words.items.map(item=>item.str+(item.hasEOL?'\n':' ')).join('').trim();
          if(text.length<20) {
            const viewport=page.getViewport({scale:1.5});
            const canvas=document.createElement('canvas');canvas.width=viewport.width;canvas.height=viewport.height;
            await page.render({canvasContext:canvas.getContext('2d'),viewport}).promise;
            text=await ocr(canvas);
          }
          pages.push(`[Page ${i}]\n${text}`);page.cleanup();
        }
        return pages.join('\n\n');
      } finally { await task.destroy(); }
    }
    if(format==='docx') {
      await loadScript('vendor/mammoth.browser.min.js');
      return (await mammoth.extractRawText({arrayBuffer:bytes.buffer.slice(bytes.byteOffset,bytes.byteOffset+bytes.byteLength)})).value;
    }
    return new TextDecoder().decode(bytes);
  }
  async function readFile(file, kind) {
    if(file.size>8*1024*1024)throw new Error(`${file.name}: files must be 8 MB or smaller.`);
    if(kind==='image') {
      if(!/^image\/(png|jpeg|webp)$/.test(file.type))throw new Error(`${file.name}: choose a PNG, JPEG, or WebP image.`);
      const image=new Image();const url=URL.createObjectURL(file);
      try {
        image.src=url;await image.decode();
        const scale=Math.min(1,2400/Math.max(image.width,image.height));
        const canvas=document.createElement('canvas');canvas.width=Math.round(image.width*scale);canvas.height=Math.round(image.height*scale);
        canvas.getContext('2d').drawImage(image,0,0,canvas.width,canvas.height);
        return await ocr(canvas);
      } finally {URL.revokeObjectURL(url);}
    }
    const extension=file.name.split('.').pop().toLowerCase();
    if(!['pdf','docx','txt','md','csv','json'].includes(extension))throw new Error(`${file.name}: use PDF, DOCX, TXT, Markdown, CSV, or JSON.`);
    return documentText(new Uint8Array(await file.arrayBuffer()),extension,file.name);
  }
  async function addSource(source) {
    source.content=source.content.trim();
    if(source.content.length<3)throw new Error(`${source.title}: no readable text found. Try a clearer image or paste the text.`);
    if(source.content.length>100000)throw new Error(`${source.title}: more than 100,000 characters. Split this into smaller sources.`);
    return config.api('add',importWorkspace,source);
  }
  function open(workspace,kind) {
    if(busy)return;
    importWorkspace=workspace.id;importKind=kind;
    document.querySelector('#knowledge-import-form').reset();document.querySelector('#close-knowledge').textContent='Cancel';
    document.querySelector('#knowledge-import-error').textContent='';progress('');
    document.querySelector('#knowledge-import-title').textContent={text:'Paste event information',link:'Import links',image:'Read images',document:'Import documents'}[kind];
    document.querySelector('#knowledge-text-fields').hidden=kind!=='text';
    document.querySelector('#knowledge-link-fields').hidden=kind!=='link';
    document.querySelector('#knowledge-file-fields').hidden=!['image','document'].includes(kind);
    document.querySelector('#knowledge-title').required=kind==='text';document.querySelector('#knowledge-text').required=kind==='text';
    document.querySelector('#knowledge-links').required=kind==='link';document.querySelector('#knowledge-files').required=['image','document'].includes(kind);
    document.querySelector('#knowledge-files').accept=kind==='image'?'image/png,image/jpeg,image/webp':'.pdf,.docx,.txt,.md,.csv,.json';
    document.querySelector('#knowledge-file-hint').textContent=kind==='image'?'Choose up to 10 images. English text is read automatically; review it for OCR errors.':'Choose up to 10 documents, 8 MB each. PDFs can have up to 50 pages. Scanned pages use text recognition.';
    dialog.showModal();
  }
  document.querySelector('#close-knowledge').addEventListener('click',()=>{if(!busy)dialog.close();});
  dialog.addEventListener('cancel',event=>{if(busy)event.preventDefault();});
  document.querySelector('#knowledge-import-form').addEventListener('submit',async event=>{
    event.preventDefault();if(busy)return;busy=true;
    const button=document.querySelector('#import-knowledge');button.disabled=true;document.querySelector('#close-knowledge').disabled=true;
    const messages=[];let saved=0;
    try {
      if(importKind==='text') {
        await addSource({title:document.querySelector('#knowledge-title').value.trim(),content:document.querySelector('#knowledge-text').value,kind:'text',url:''});saved++;
      } else if(importKind==='link') {
        const links=[...new Set(document.querySelector('#knowledge-links').value.split(/\n/).map(v=>v.trim()).filter(Boolean))];
        if(!links.length||links.length>10)throw new Error('Add between 1 and 10 links.');
        for(const link of links) {
          try {
            const url=new URL(link);if(url.protocol!=='https:')throw new Error('Use HTTPS links.');
            progress(`Reading ${link}`);
            const data=await config.importLink(importWorkspace,link);
            let content=data.content;
            if(data.base64)content=await documentText(Uint8Array.from(atob(data.base64),c=>c.charCodeAt(0)),data.format,data.name);
            await addSource({title:(data.title||data.name||url.hostname).slice(0,200),content,kind:'link',url:link});saved++;messages.push(`Imported: ${link}`);
          } catch(error){messages.push(`Could not import ${link}: ${error.message}`);}
        }
      } else {
        const files=[...document.querySelector('#knowledge-files').files];
        if(!files.length||files.length>10)throw new Error('Choose between 1 and 10 files.');
        for(const file of files) {
          try {progress(`Reading ${file.name}`);await addSource({title:file.name.slice(0,200),content:await readFile(file,importKind),kind:importKind,url:''});saved++;messages.push(`Imported: ${file.name}`);}
          catch(error){messages.push(`Could not import ${file.name}: ${error.message}`);}
        }
      }
      progress(`${saved} source${saved===1?'':'s'} saved for review. Publish them in Knowledge to enable automatic replies.\n${messages.join('\n')}`);
      if(saved) {await config.changed();await refreshPanel(importWorkspace);}
      if(importKind==='text'&&saved)dialog.close();
    } catch(error){document.querySelector('#knowledge-import-error').textContent=error.message;}
    finally {
      if(readerWorker){await readerWorker.terminate();readerWorker=null;}
      busy=false;button.disabled=false;document.querySelector('#close-knowledge').disabled=false;document.querySelector('#close-knowledge').textContent='Done';
    }
  });
  let panelVersion=0;
  async function refreshPanel(workspaceId) {
    const panel=document.querySelector('#event-panel');
    if(panel?.dataset.knowledgeWorkspace===workspaceId)await render({id:workspaceId},panel);
  }
  async function renderAnswerSettings(workspaceId,panel) {
    const box=panel.querySelector('[data-answer-settings]');if(!box)return;
    try {
      const settings=await config.answerSettings(workspaceId);
      if(!box.isConnected || panel.dataset.knowledgeWorkspace!==workspaceId)return;
      box.innerHTML=`<h3>Automatic reply style</h3><p class="scan-note">Choose quick facts or a more natural AI reply. Replies use your published material and the attendee’s selected language.</p><label class="field-label" for="workspace-answer-mode">Reply style</label><select id="workspace-answer-mode"><option value="concise" ${settings.mode==='concise'?'selected':''}>Concise answers</option><option value="conversational" ${settings.mode==='conversational'?'selected':''} ${settings.aiAvailable?'':'disabled'}>Conversational AI</option></select><button type="button" class="secondary-button" data-save-answer-mode>Save reply style</button><p class="scan-note">${settings.aiAvailable?'AI is provided by the organization running Quibly. Attendees do not need an AI account or payment details.':'Conversational AI is available when the organization enables its AI connection.'}</p>${settings.aiAvailable?`<p class="scan-note">Conversational AI attempts this month: ${escape(settings.used)} / ${escape(settings.monthlyLimit)}</p>`:''}<p data-answer-settings-status role="status" aria-live="polite"></p>`;
    } catch(error) {
      if(box.isConnected)box.innerHTML=`<h3>Automatic reply style</h3><p class="scan-note">${escape(error.message)}</p>`;
    }
  }
  async function render(workspace,panel) {
    const version=++panelVersion;panel.dataset.knowledgeWorkspace=workspace.id;
    panel.innerHTML='<h2>Knowledge</h2><p class="subtitle">Loading event sources…</p>';
    try {
      const {sources}=await config.api('list',workspace.id,{});
      if(version!==panelVersion||!panel.isConnected)return;
      const publishedCount=sources.filter(s=>s.published).length;
      panel.innerHTML=`<h2>Event knowledge</h2><p class="subtitle">Add the material once. Published sources support automatic answers with citations when attendees ask questions.</p><section class="answer-mode-settings" data-answer-settings><h3>Automatic reply style</h3><p class="scan-note">Loading reply settings…</p></section><div class="knowledge-options">${[['text','Paste text','Schedules, policies, or copied notes'],['link','Links','Several public URLs at once'],['image','Images','Read text from photos and screenshots'],['document','Documents','PDF, Word, or text files']].map(([key,title,copy])=>`<button type="button" data-import-kind="${key}"><strong>${title}</strong><span>${copy}</span></button>`).join('')}</div><div class="knowledge-summary"><span>${publishedCount} published · ${sources.filter(s=>!s.published).length} for review</span>${sources.some(s=>!s.published)?'<button type="button" class="secondary-button" data-publish-all>Publish all drafts</button>':''}</div>${sources.length && !publishedCount ? '<p class="publication-notice">Automatic source replies are not enabled yet. Review your sources, then select Publish source or Publish all drafts.</p>' : ''}${publishedCount?'<div class="knowledge-preparation"><button type="button" class="secondary-button" data-prepare-knowledge>Prepare automatic answers</button><p class="scan-note">Prepare published passages for meaning-based search. This may take a moment for larger sources.</p><p class="knowledge-preparation-status" role="status" aria-live="polite"></p></div>':''}<p class="scan-note">Published material can be quoted to any attendee in this event. Review extracted text for accuracy before publishing.</p><div class="source-list">${sources.length?sources.map(source=>{
        const draft=drafts.get(`${workspace.id}:${source.id}`)||source;
        return `<details class="source-card" data-source="${escape(source.id)}"><summary><span>${escape(source.title)}</span><small>${source.published?'Published':'For review'} · ${escape(source.kind)}</small></summary><label class="field-label">Source title<input data-source-title maxlength="200" value="${escape(draft.title)}"></label><label class="field-label">Extracted text<textarea data-source-content rows="8" maxlength="100000">${escape(draft.content)}</textarea></label>${source.url?`<p class="source-reference">${escape(source.url)}</p>`:''}<div class="source-actions"><button type="button" class="secondary-button" data-source-save="${source.id}">Save text</button><button type="button" class="primary-button" data-source-publish="${source.id}" data-next-published="${!source.published}">${source.published?'Unpublish':'Publish source'}</button><button type="button" class="source-delete" data-source-delete="${source.id}">Remove</button></div></details>`;
      }).join(''):'<div class="workspace-empty">Start with a few links, documents, images, or pasted notes.</div>'}</div><p class="knowledge-action-error" role="alert"></p>`;
      void renderAnswerSettings(workspace.id,panel);
      panel.oninput=event=>{
        const card=event.target.closest('[data-source]');if(!card)return;
        drafts.set(`${workspace.id}:${card.dataset.source}`,{title:card.querySelector('[data-source-title]').value,content:card.querySelector('[data-source-content]').value});
      };
      panel.onclick=async event=>{
        const button=event.target.closest('button');if(!button)return;
        if(button.dataset.importKind){open(workspace,button.dataset.importKind);return;}
        button.disabled=true;
        try {
          if(button.hasAttribute('data-save-answer-mode')) {
            const mode=panel.querySelector('#workspace-answer-mode').value;
            await config.answerSettings(workspace.id,mode);
            await renderAnswerSettings(workspace.id,panel);
            panel.querySelector('[data-answer-settings-status]').textContent='Reply style saved for new questions.';
            return;
          }
          if(button.hasAttribute('data-prepare-knowledge')) {
            const status=panel.querySelector('.knowledge-preparation-status');
            status.textContent='Preparing published passages…';
            const result=await config.prepare(workspace.id,message=>{if(status)status.textContent=message;});
            status.textContent=`Ready! Prepared ${result.processed} passages. Meaning-based search is ready for this workspace.`;
            return;
          }
          if(button.hasAttribute('data-publish-all')) {
            for(const source of sources.filter(s=>!s.published)) {
              const draft=drafts.get(`${workspace.id}:${source.id}`)||source;
              await config.api('update',workspace.id,{sourceId:source.id,title:draft.title,content:draft.content,published:true});drafts.delete(`${workspace.id}:${source.id}`);
            }
          } else {
            const id=button.dataset.sourceSave||button.dataset.sourcePublish||button.dataset.sourceDelete;
            if(!id)return;
            if(button.dataset.sourceDelete) {
              if(!confirm('Remove this source? It will no longer be used for new automatic answers.'))return;
              await config.api('delete',workspace.id,{sourceId:id});
            } else {
              const source=sources.find(s=>s.id===id),draft=drafts.get(`${workspace.id}:${id}`)||source;
              await config.api('update',workspace.id,{sourceId:id,title:draft.title,content:draft.content,published:button.dataset.sourcePublish?button.dataset.nextPublished==='true':source.published});
            }
            drafts.delete(`${workspace.id}:${id}`);
          }
          await config.changed();await refreshPanel(workspace.id);
        } catch(error){if(panel.isConnected)panel.querySelector('.knowledge-action-error').textContent=error.message;}
        finally{button.disabled=false;}
      };
    } catch(error){if(version===panelVersion&&panel.isConnected)panel.innerHTML=`<h2>Knowledge</h2><p role="alert">${escape(error.message)}</p>`;}
  }
  window.QuiblyKnowledge={configure:options=>{config=options;},render,readFile,documentText};
})();
