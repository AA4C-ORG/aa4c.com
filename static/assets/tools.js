'use strict';
if (navigator.clipboard && window.isSecureContext) {
  document.querySelectorAll('.clipboard').forEach(node => {
    const b = document.createElement('button');
    const code = node.querySelector('code');
    b.textContent = '复制';
    b.setAttribute('aria-live','polite');
    b.addEventListener('click',async () => {
      try {
        await navigator.clipboard.writeText(code.textContent);
        b.textContent='已复制';
      } catch {
        const range = document.createRange();
        range.selectNodeContents(code);
        const sel = window.getSelection();
        sel.removeAllRanges();
        sel.addRange(range);
        b.textContent='请手动复制';
      }
      setTimeout(() => b.textContent='复制',2100);
    });
    node.appendChild(b);
  });
}
const list=document.querySelector('.filters');
if(list){
  const search=list.querySelector('input');
  const level=list.querySelector('select');
  const rows=[...document.querySelectorAll('.command')];
  const counter=list.querySelector('output');
  function match() {
    const term=search.value.toLowerCase().trim();
    let count=0;
    for (const row of rows) {
      row.hidden = !(row.querySelector('summary').textContent.toLowerCase().includes(term)
                     && (!level.value || level.value===row.dataset.tier));
      if (!row.hidden) count++;
    }
    counter.textContent=count ? count+' 项' : '无匹配项';
  }
  list.hidden=false;
  search.addEventListener('input',match);
  level.addEventListener('change',match);
  list.querySelector('button').addEventListener('click',()=>{search.value='';level.value='';match();search.focus()});
  document.addEventListener('keydown',e=>{
    if (e.key==='/' && !e.metaKey && !e.ctrlKey && !e.altKey && !['INPUT','TEXTAREA','SELECT'].includes(document.activeElement?.tagName)) {
      e.preventDefault();
      search.focus();
    } else if (e.key==='Escape' && document.activeElement===search && search.value) {
      search.value='';
      match();
    }
  });
  match();
}

if (list) {
  function focusCommand() {
    const row = document.getElementById(location.hash.slice(1));
    if (row && row.classList.contains('command')) {
      if(row.hidden) list.querySelector('button').click();
      row.open = true;
      row.scrollIntoView({block:'start'});
    }
  }
  focusCommand();
  window.addEventListener('hashchange',focusCommand);
}
