/* Focused parish family/sacrament records and printable status reports. */
(function () {
  const P = window.Parish, V = P.views;
  const SACRAMENTS = {
    baptism: 'Ubatizo',
    first_communion: 'Komunio ya Kwanza',
    confirmation: 'Kipaimara',
  };
  const TYPE_LABEL = { marriage: 'Ndoa ya Kanisa', ...SACRAMENTS };
  const scopeName = id => {
    if (!id) return 'Parokia nzima';
    const u = P.ref.unitsById[id];
    return !u ? 'Eneo lililochaguliwa' : `${u.unit_type === 'kigango' ? 'Kigango cha' : 'Jumuiya ya'} ${u.name}`;
  };
  const allowedUnits = scope => {
    if (!scope) return null;
    const u = P.ref.unitsById[scope];
    return !u ? [] : u.unit_type === 'kigango'
      ? [u.id, ...P.unitsOf('jumuiya').filter(j => j.parent_id === u.id).map(j => j.id)]
      : [u.id];
  };

  P.openSacramentEditor = async (person, saved = []) => {
    const byCode = Object.fromEntries(saved.map(x => [x.sacrament_code, x]));
    const body = `<p class="pm-muted">${P.esc(person.full_name)} · rekodi hali na tarehe ya sakramenti.</p>
      <div class="pm-sacrament-edit">${Object.entries(SACRAMENTS).map(([code,label]) => {
        const r = byCode[code];
        return `<fieldset><legend><label><input type="checkbox" name="has_${code}" ${r ? 'checked' : ''}> ${label}</label></legend>
          <label>Tarehe (hiari)<input type="date" name="date_${code}" value="${P.esc(r?.received_on || '')}"></label>
          <label>Parokia / mahali (hiari)<input name="place_${code}" maxlength="120" value="${P.esc(r?.celebration_parish || '')}"></label>
          <label>Namba ya cheti (hiari)<input name="cert_${code}" maxlength="80" value="${P.esc(r?.certificate_no || '')}"></label>
        </fieldset>`;
      }).join('')}</div>
      <p class="pm-muted pm-small">Mpangilio ni Ubatizo → Komunio ya Kwanza → Kipaimara. Hatua inayofuata hufunguka baada ya ya awali. Ukiondoa hatua ya awali, mfumo utaomba uthibitishe kuondoa pia hatua zinazotegemea.</p>`;
    const values = await P.modal({ title: `Sakramenti · ${person.full_name}`, body, submit: 'Hifadhi rekodi', wide: true, onOpen: wireSacramentSequence });
    if (!values) return;
    const sequence = Object.keys(SACRAMENTS);
    for (let i=sequence.length-1;i>=0;i--) {
      const code=sequence[i];
      if (!values[`has_${code}`] && byCode[code]) {
        await P.q(P.from('parishioner_sacraments').delete().eq('parishioner_id', person.id).eq('sacrament_code', code));
      }
    }
    for (const [code] of Object.entries(SACRAMENTS)) {
      if (values[`has_${code}`]) {
        await P.q(P.from('parishioner_sacraments').upsert({
          parishioner_id: person.id,
          sacrament_code: code,
          received_on: values[`date_${code}`] || null,
          celebration_parish: values[`place_${code}`] || null,
          certificate_no: values[`cert_${code}`] || null,
        }, { onConflict: 'parishioner_id,sacrament_code' }));
      }
    }
    Toast.success('Rekodi za sakramenti zimehifadhiwa.');
    P.refresh();
  };

  const wireSacramentSequence = modal => {
    const codes=Object.keys(SACRAMENTS), boxes=Object.fromEntries(codes.map(code=>[code,modal.querySelector(`[name="has_${code}"]`)]));
    const sync=()=>codes.forEach((code,i)=>{boxes[code].disabled=i>0&&!boxes[codes[i-1]].checked&&!boxes[code].checked;});
    codes.forEach((code,i)=>boxes[code].addEventListener('change',async()=>{
      if(boxes[code].checked&&i>0&&!boxes[codes[i-1]].checked){boxes[code].checked=false;Toast.info(`Rekodi kwanza ${SACRAMENTS[codes[i-1]]}.`);sync();return;}
      if(!boxes[code].checked){
        const later=codes.slice(i+1).filter(next=>boxes[next].checked);
        if(later.length&&!await P.confirm('Ondoa rekodi zinazofuata?',`Kuondoa ${SACRAMENTS[code]} kutahitaji pia kuondoa: ${later.map(x=>SACRAMENTS[x]).join(', ')}. Hifadhi itatekeleza mabadiliko haya.`,'Endelea')){boxes[code].checked=true;sync();return;}
        later.forEach(next=>{boxes[next].checked=false;});
      }
      sync();
    }));
    sync();
  };

  P.openMarriageEditor = async family => {
    const members=await P.q(P.from('parishioners').select('id,full_name,gender').eq('family_id',family.id).eq('membership_status','active').order('full_name'));
    const memberIds=members.map(p=>p.id);
    const records=memberIds.length?await P.q(P.from('parishioner_sacraments').select('parishioner_id,sacrament_code').in('parishioner_id',memberIds)):[];
    const completed=new Map();
    records.forEach(r=>{const set=completed.get(r.parishioner_id)||new Set();set.add(r.sacrament_code);completed.set(r.parishioner_id,set);});
    const eligible=p=>['baptism','first_communion','confirmation'].every(code=>completed.get(p.id)?.has(code));
    const husbands=members.filter(p=>p.gender==='male'&&eligible(p));
    const wives=members.filter(p=>p.gender==='female'&&eligible(p));
    const options=(rows,selected)=>`<option value="">Chagua…</option>${rows.map(p=>`<option value="${P.esc(p.id)}" ${selected===p.id?'selected':''}>${P.esc(p.full_name)}</option>`).join('')}`;
    const candidateHint=!husbands.length||!wives.length?'<p class="pm-alert pm-alert--info pm-span2">Ili kuonekana hapa, rekodi kwanza sakramenti zote tatu na jinsia ya mume na mke kwenye taarifa zao.</p>':'';
    const values = await P.modal({
      title: `Ndoa ya Kanisa · ${family.family_name}`,
      body: `<div class="pm-form">
        <label>Hali<select name="catholic_marriage_status"><option value="unknown" ${family.catholic_marriage_status === 'unknown' ? 'selected' : ''}>Haijarekodiwa</option><option value="yes" ${family.catholic_marriage_status === 'yes' ? 'selected' : ''}>Ndiyo, wamefunga ndoa ya Kanisa</option><option value="no" ${family.catholic_marriage_status === 'no' ? 'selected' : ''}>Hapana</option></select></label>
        <label>Mume<select name="catholic_marriage_husband_id" data-marriage-spouse>${options(husbands,family.catholic_marriage_husband_id)}</select></label>
        <label>Mke<select name="catholic_marriage_wife_id" data-marriage-spouse>${options(wives,family.catholic_marriage_wife_id)}</select></label>
        <label>Tarehe (hiari)<input type="date" name="catholic_marriage_on" value="${P.esc(family.catholic_marriage_on || '')}"></label>
        <label class="pm-span2">Parokia / mahali (hiari)<input name="catholic_marriage_parish" maxlength="120" value="${P.esc(family.catholic_marriage_parish || '')}"></label>
      </div>${candidateHint}<p class="pm-muted pm-small">Orodha inaonyesha wanafamilia wenye Ubatizo, Komunio ya Kwanza na Kipaimara. Chagua mume na mke ili kurekodi ndoa yao ya Kanisa.</p>`,
      onOpen:m=>{
        const status=m.querySelector('[name=catholic_marriage_status]'),spouses=[...m.querySelectorAll('[data-marriage-spouse]')];
        const sync=()=>{const required=status.value==='yes';spouses.forEach(s=>{s.required=required;s.disabled=!required;});};
        status.addEventListener('change',sync);sync();
      },
    });
    if (!values) return;
    const yes = values.catholic_marriage_status === 'yes';
    await P.q(P.from('families').update({
      catholic_marriage_status: values.catholic_marriage_status,
      catholic_marriage_husband_id: yes ? values.catholic_marriage_husband_id || null : null,
      catholic_marriage_wife_id: yes ? values.catholic_marriage_wife_id || null : null,
      catholic_marriage_on: yes ? values.catholic_marriage_on || null : null,
      catholic_marriage_parish: yes ? values.catholic_marriage_parish || null : null,
    }).eq('id', family.id));
    Toast.success('Taarifa ya ndoa imehifadhiwa.');
    P.refresh();
  };

  V.sacraments = {
    title: 'Familia na Sakramenti', perm: 'registry.read',
    async render(el, params) {
      const type = TYPE_LABEL[params.type] ? params.type : 'marriage';
      const state = type==='marriage' ? (['all','married','unmarried','pending'].includes(params.state)?params.state:'married') : (['all','recorded','pending'].includes(params.state)?params.state:'all');
      const scope = params.scope || P.scopeUnit() || '';
      const familyParam = params.family || '';
      const fromDate=params.from||'', toDate=params.to||'';
      const unitOptions = P.unitOptions(['kigango','jumuiya'], { blank: 'Parokia nzima', selected: scope });
      el.innerHTML = `<div class="pm-head"><div><p class="pm-eyebrow">REJISTA YA PAROKIA</p><h1 class="pm-h1">Familia na Sakramenti</h1><p class="pm-muted">Rekodi ndoa ya Kanisa na sakramenti kwa kila muumini; chapisha orodha kwa parokia, kigango au jumuiya.</p></div></div>
        <section class="pm-card pm-pad"><form class="pm-form pm-sacrament-filters" data-sac-filter>
          <label>Taarifa<select name="type">${Object.entries(TYPE_LABEL).map(([k,v])=>`<option value="${k}" ${type===k?'selected':''}>${v}</option>`).join('')}</select></label>
          <label>Eneo<select name="scope">${unitOptions}</select></label>
          <label>Hali<select name="state">${type==='marriage'?`<option value="all" ${state==='all'?'selected':''}>Zote</option><option value="married" ${state==='married'?'selected':''}>Waliofunga ndoa</option><option value="unmarried" ${state==='unmarried'?'selected':''}>Hawajafunga ndoa</option><option value="pending" ${state==='pending'?'selected':''}>Haijarekodiwa</option>`:`<option value="all" ${state==='all'?'selected':''}>Zote</option><option value="recorded" ${state==='recorded'?'selected':''}>Imerekodiwa</option><option value="pending" ${state==='pending'?'selected':''}>Bado haijarekodiwa</option>`}</select></label>
          <label>Panga kwa<select name="sort"><option value="jumuiya">Jumuiya</option><option value="family" ${params.sort==='family'?'selected':''}>Familia</option><option value="name" ${params.sort==='name'?'selected':''}>Jina</option><option value="status" ${params.sort==='status'?'selected':''}>Hali</option></select></label>
          ${type==='marriage'?`<label>Kuanzia tarehe<input type="date" name="from" value="${P.esc(fromDate)}"></label><label>Hadi tarehe<input type="date" name="to" value="${P.esc(toDate)}"></label><p class="pm-muted pm-small pm-span2">Acha tarehe wazi kuona wote waliofunga ndoa bila kujali tarehe.</p>`:''}
          ${familyParam ? `<input type="hidden" name="family" value="${P.esc(familyParam)}">` : ''}
          <div class="pm-span2"><button class="pm-btn pm-btn--primary"><span class="material-symbols-outlined">filter_alt</span>Onyesha taarifa</button></div>
        </form></section><section class="pm-card pm-sacrament-report" data-sac-output>${P.loading()}</section>`;
      const form = el.querySelector('[data-sac-filter]');
      form.addEventListener('submit',e=>{e.preventDefault();const from=form.querySelector('[name=from]')?.value||'',to=form.querySelector('[name=to]')?.value||'';if(type==='marriage'&&from&&to&&from>to){Toast.info('Tarehe ya kuanzia isiwe baada ya tarehe ya mwisho.');return;}P.go('#/sacraments?'+new URLSearchParams(Object.fromEntries(new FormData(form))));});
      const output = el.querySelector('[data-sac-output]');
      try {
        let families = await P.q(P.from('families').select('id,family_name,family_code,jumuiya_id,catholic_marriage_status,catholic_marriage_on,catholic_marriage_parish,catholic_marriage_husband_id,catholic_marriage_wife_id,parishioners!parishioners_family_id_fkey(id,full_name,gender,birth_year,relationship,family_id,jumuiya_id,membership_status)').eq('status','active').order('family_name').limit(10000));
        let people = await P.q(P.from('parishioners').select('id,full_name,gender,birth_year,relationship,family_id,jumuiya_id').eq('membership_status','active').order('full_name').limit(20000));
        if (familyParam) families = families.filter(f=>f.id===familyParam);
        const children = allowedUnits(scope);
        if (children) {
          families = families.filter(f=>children.includes(f.jumuiya_id));
        }
        const familyPeople=families.flatMap(f=>(f.parishioners||[]).filter(p=>p.membership_status==='active').map(p=>({...p,family_id:f.id,jumuiya_id:f.jumuiya_id||p.jumuiya_id})));
        const peopleById=new Map(people.map(p=>[p.id,p]));familyPeople.forEach(p=>peopleById.set(p.id,p));people=[...peopleById.values()];
        const familyById = Object.fromEntries(families.map(f=>[f.id,f]));
        if (children) people=people.filter(p=>children.includes(familyById[p.family_id]?.jumuiya_id||p.jumuiya_id));
        if (familyParam) people = people.filter(p=>p.family_id===familyParam);
        const records = people.length ? await P.q(P.from('parishioner_sacraments').select('id,parishioner_id,sacrament_code,received_on,celebration_parish,certificate_no,notes').eq('parish_id',P.ref.parish.id).limit(20000)) : [];
        const byPerson = Object.groupBy ? Object.groupBy(records, r=>r.parishioner_id) : records.reduce((m,r)=>((m[r.parishioner_id] ||= []).push(r),m),{});
        const rows = type === 'marriage'
          ? families.map(f=>({ ...f, family_name:f.family_name, husband_name:peopleById.get(f.catholic_marriage_husband_id)?.full_name||'—',wife_name:peopleById.get(f.catholic_marriage_wife_id)?.full_name||'—',jumuiya_name:P.ref.unitsById[f.jumuiya_id]?.name||'—', people_count:(f.parishioners||[]).filter(p=>p.membership_status==='active').length,
              status:f.catholic_marriage_status==='yes'?'Imerekodiwa — Ndiyo':f.catholic_marriage_status==='no'?'Imerekodiwa — Hapana':'Haijarekodiwa' }))
          : people.map(p=>{const r=(byPerson[p.id]||[]).find(x=>x.sacrament_code===type);const f=familyById[p.family_id];return { ...p, record:r, family_name:f?.family_name||'Bila familia',jumuiya_name:P.ref.unitsById[p.jumuiya_id||f?.jumuiya_id]?.name||'—',status:r?'Imepokelewa':'Haijarekodiwa'};});
        const married = type==='marriage' ? rows.filter(r=>r.catholic_marriage_status==='yes').length : 0;
        const unmarried = type==='marriage' ? rows.filter(r=>r.catholic_marriage_status==='no').length : 0;
        const recorded = type==='marriage' ? married+unmarried : rows.filter(r=>!!r.record).length;
        const pending = rows.length-recorded;
        let filtered = rows.filter(r=>type==='marriage'
          ? state==='all'||(state==='married'?r.catholic_marriage_status==='yes':state==='unmarried'?r.catholic_marriage_status==='no':r.catholic_marriage_status==='unknown')
          : state==='all'||(state==='recorded'?!!r.record:!r.record));
        if(type==='marriage'&&(fromDate||toDate))filtered=filtered.filter(r=>r.catholic_marriage_status==='yes'&&r.catholic_marriage_on&&(!fromDate||r.catholic_marriage_on>=fromDate)&&(!toDate||r.catholic_marriage_on<=toDate));
        const sort = params.sort || 'jumuiya';
        filtered.sort((a,b)=>String(sort==='status'?a.status:sort==='family'?a.family_name:sort==='name'?a.full_name||a.family_name:a.jumuiya_name).localeCompare(String(sort==='status'?b.status:sort==='family'?b.family_name:sort==='name'?b.full_name||b.family_name:b.jumuiya_name),'sw'));
        const scopeLabel = `${scopeName(scope)}${familyParam&&families[0]?` · ${families[0].family_name}`:''}`;
        const dateRange=fromDate||toDate?` · ${fromDate?P.date(fromDate):'Mwanzo'} – ${toDate?P.date(toDate):'Sasa'}`:'';
        const dateName = type==='marriage'?'Ndoa ya Kanisa':SACRAMENTS[type];
        const dataRows = filtered.map(r=> type==='marriage'
          ? {'Familia':r.family_name,'Mume':r.husband_name,'Mke':r.wife_name,'Namba':r.family_code||'','Jumuiya':r.jumuiya_name,'Wanafamilia':r.people_count,'Hali':r.status,'Tarehe':r.catholic_marriage_on||'','Parokia ya ndoa':r.catholic_marriage_parish||''}
          : {'Jina':r.full_name,'Familia':r.family_name,'Jumuiya':r.jumuiya_name,'Hali':r.status,'Tarehe':r.record?.received_on||'','Mahali':r.record?.celebration_parish||'','Cheti':r.record?.certificate_no||''});
        const kpis = type==='marriage'
          ? `${P.kpi('Familia',P.num(rows.length),'groups')}${P.kpi('Ndoa za Kanisa',P.num(married),'favorite','pm-kpi--teal')}${P.kpi('Bila ndoa ya Kanisa',P.num(unmarried),'home')}${P.kpi('Haijarekodiwa',P.num(pending),'pending_actions')}`
          : `${P.kpi('Waumini',P.num(rows.length),'groups')}${P.kpi('Imerekodiwa',P.num(recorded),'verified_user','pm-kpi--teal')}${P.kpi('Haijarekodiwa',P.num(pending),'pending_actions')}`;
        output.innerHTML = `${P.reportHeader(`${dateName} · ${P.num(filtered.length)} ${type==='marriage'?'familia':'waumini'}${dateRange}`,scopeLabel)}
          <div class="pm-kpis">${kpis}</div>
          <p class="pm-muted pm-small">“Haijarekodiwa” humaanisha taarifa bado haijaingizwa kwenye mfumo; ofisi ithibitishe hali halisi kabla ya kuitafsiri kuwa haijapokelewa.</p>
          <div class="pm-report-output-actions"><button class="pm-btn pm-btn--sm" data-sac-excel><span class="material-symbols-outlined">download</span>Excel</button><button class="pm-btn pm-btn--sm" data-sac-pdf><span class="material-symbols-outlined">download</span>Pakua PDF</button><button class="pm-btn pm-btn--primary pm-btn--sm" data-sac-print><span class="material-symbols-outlined">print</span>Chapa / PDF</button></div>
          ${type==='marriage' ? P.reportTable(filtered,[
            {key:'family_name',label:'Familia',html:f=>`<b>${P.esc(f.family_name)}</b><small class="pm-muted pm-block">Na. ${P.esc(f.family_code||'—')}</small>`},
            {key:'jumuiya_name',label:'Jumuiya'}, {key:'husband_name',label:'Mume'}, {key:'wife_name',label:'Mke'},
            {key:'status',label:'Ndoa ya Kanisa',html:f=>P.badge(f.status,f.catholic_marriage_status==='yes'?'teal':f.catholic_marriage_status==='no'?'gold':'muted')},
            {key:'catholic_marriage_on',label:'Tarehe',fmt:v=>v?P.date(v):'—'}, {key:'catholic_marriage_parish',label:'Parokia',fmt:v=>v||'—'},
            {key:'id',label:'',html:f=>P.can('registry.write')?`<button class="pm-btn pm-btn--sm" data-marriage="${f.id}">Rekodi</button>`:''}],{empty:'Hakuna familia kwenye eneo hili.'})
          : P.reportTable(filtered,[
            {key:'full_name',label:'Muumini'}, {key:'family_name',label:'Familia'}, {key:'jumuiya_name',label:'Jumuiya'},
            {key:'status',label:dateName,html:p=>P.badge(p.status,p.record?'teal':'muted')},
            {key:'record',label:'Tarehe',html:p=>p.record?.received_on?P.date(p.record.received_on):'—'},
            {key:'record',label:'Parokia / mahali',html:p=>P.esc(p.record?.celebration_parish||'—')},
            {key:'id',label:'',html:p=>P.can('registry.write')?`<button class="pm-btn pm-btn--sm" data-sac-person="${p.id}">Rekodi</button>`:''}],{empty:'Hakuna waumini kwenye eneo hili.'})}`;
        output.querySelector('[data-sac-print]').addEventListener('click',()=>P.print(`${dateName}${dateRange} · ${scopeLabel}`,{orientation:'landscape'}));
        output.querySelector('[data-sac-pdf]').addEventListener('click',e=>P.downloadReportPdf(output,`${dateName} ${fromDate} ${toDate}`,{orientation:'landscape',button:e.currentTarget}));
        output.querySelector('[data-sac-excel]').addEventListener('click',()=>P.exportExcel(`familia_sakramenti_${type}`,{Ripoti:dataRows}));
        output.querySelectorAll('[data-marriage]').forEach(b=>b.addEventListener('click',()=>P.openMarriageEditor(familyById[b.dataset.marriage])));
        output.querySelectorAll('[data-sac-person]').forEach(b=>b.addEventListener('click',()=>P.openSacramentEditor(people.find(p=>p.id===b.dataset.sacPerson),byPerson[b.dataset.sacPerson]||[])));
      } catch (err) {
        output.innerHTML = `<div class="pm-alert pm-alert--error">${P.esc(P.friendlyError(err))}</div>`;
      }
    },
  };
})();
