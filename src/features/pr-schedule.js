import { businessDateAtShop, timeAtShop } from './booking-slots.js?v=category-booking-hours';

function node(tag, text, className) {
  const element = document.createElement(tag);
  if (text) element.textContent = text;
  if (className) element.className = className;
  return element;
}

function field(label, input) {
  const element = node('label',null,'field');
  element.append(node('span',label),input);
  return element;
}

function button(label, action) {
  const element = node('button',label,'btn soft small');
  element.type = 'button';
  element.onclick = action;
  return element;
}

function control(type, value) {
  const input = node('input');
  input.type = type;
  input.value = value;
  return input;
}

const statuses = {
  pending_payment:'รอชำระเงิน', slip_review:'รอตรวจสลิป', pending_confirm:'รอยืนยัน',
  confirmed:'ยืนยันแล้ว', checked_in:'เช็กอินแล้ว', completed:'เสร็จแล้ว'
};
const errorMessages = {
  PR_FIXED_ROUND:'รอบนี้กำหนดเวลาสิ้นสุดไว้แล้ว',
  PR_MINIMUM_HOUR:'รอบนี้ต้องมีอย่างน้อย 1 ชั่วโมง',
  PR_SLOT_UNAVAILABLE:'ช่วงเวลานี้มีคิวของพนักงานคนนี้อยู่แล้ว',
  PR_CANCELLATION_REASON:'กรุณาระบุเหตุผลในการยกเลิก',
  PR_INVALID_REMINDER_GROUP:'กรุณาเลือกกลุ่ม LINE ที่เชื่อมกับร้านนี้',
  PR_HAS_OPEN_BOOKINGS:'ยังมีการจองหรือรอบที่เปิดอยู่ กรุณาจบหรือจัดการคิวก่อนนำพนักงานออก',
  PR_LINE_INVALID_USER:'กรอก LINE User ID ที่ขึ้นต้นด้วย U ตามด้วยอักขระ 32 ตัว',
  PR_LINE_ALREADY_LINKED:'LINE User ID นี้ผูกกับ PR คนอื่นในร้านแล้ว',
  PR_LINE_TEST_RATE_LIMIT:'รอ 30 วินาทีก่อนส่งข้อความทดสอบอีกครั้ง',
  PR_LINE_NOT_CONFIGURED:'กรุณาตั้งค่า LINE OA ของร้านก่อน',
  PR_RESOURCE_ALREADY_LINKED:'รายการนี้ผูกกับพนักงานคนอื่นแล้ว'
};
function creditHours(round) {
  const elapsed = Date.parse(round.credited || round.stopped)-Date.parse(round.started || round.start);
  return elapsed>0 ? Math.ceil(elapsed/3600000) + (Number(round.multiplier) || 1)-1 : 0;
}

export function askPrCancellation(cancel, completed = false) {
  const modal = node('dialog',null,'pr-cancel-dialog');
  const form = node('form');
  form.method = 'dialog';
  const title = node('h3','ยกเลิกการจอง PR');
  title.id = 'pr-cancel-title';
  modal.setAttribute('aria-labelledby',title.id);
  const reason = node('textarea');
  reason.required = true;
  reason.maxLength = 300;
  const actions = node('div',null,'inline-actions');
  const confirm = button('ยืนยันยกเลิก');
  confirm.type = 'submit';
  confirm.classList.replace('soft','danger');
  actions.append(button('กลับ',() => modal.close()),confirm);
  form.append(title);
  if (completed) form.append(node('p','การยกเลิกรอบที่จบแล้วจะหักชั่วโมงรอบนี้ออกจากยอดรายวัน','sub'));
  form.append(field('เหตุผลที่แจ้งพนักงาน',reason),actions);
  form.onsubmit = event => {
    event.preventDefault();
    if (!reason.value.trim()) {
      reason.setCustomValidity('กรุณาระบุเหตุผล');
      reason.reportValidity();
      return;
    }
    const value = reason.value.trim();
    modal.close();
    void cancel(value);
  };
  reason.oninput = () => reason.setCustomValidity('');
  modal.addEventListener('close',() => modal.remove());
  modal.append(form);
  document.body.append(modal);
  modal.showModal();
}

export function mountPrSchedule(root, client, shop, timezone, openBooking, closeBooking, catalog = {}) {
  const detail = node('details',null,'panel pr-schedule');
  const date = control('date',businessDateAtShop(timezone));
  const feedback = node('p');
  feedback.setAttribute('role','status');
  const content = node('div');
  const toolbar = node('div',null,'inline-actions');
  toolbar.append(field('วันทำการ',date),button('อัปเดตตาราง',load));
  const bookingSlot = node('div',null,'pr-booking-slot');
  detail.append(node('summary','ตารางจองพนักงาน PR'),toolbar,feedback,bookingSlot,content);
  root.replaceChildren(detail);
  date.onchange = load;
  detail.ontoggle = () => {
    if (detail.open) void load();
    else if (bookingSlot.childElementCount) closeBooking?.();
  };
  let revision = 0;
  let updateLiveBars = () => {};
  const timer = setInterval(() => {
    if (!detail.isConnected) {
      clearInterval(timer);
    } else if (detail.open && !document.hidden) {
      updateLiveBars();
      if (!content.inert && !content.querySelector('details[open]')) void load();
    }
  }, 15000);

  async function rpc(name, body) {
    const {data,error} = await client.rpc(name,{p_shop:shop,...body});
    if (error) throw error;
    return data;
  }

  async function save(name, body, message = 'บันทึกแล้ว') {
    if (content.inert) return;
    const resultLabel = () => [...content.querySelectorAll('[data-pr-person]')]
      .find(card => card.dataset.prPerson === body.p_person)?.querySelector('.pr-person-feedback') || feedback;
    content.inert = true;
    resultLabel().textContent = '';
    try {
      const result = await rpc(name,body);
      if (!detail.isConnected) return;
      await load();
      resultLabel().textContent = typeof message === 'function' ? message(result) : message;
    } catch (error) {
      resultLabel().textContent = errorMessages[error.message] || 'บันทึกไม่ได้ กรุณาตรวจข้อมูล เวลา และสิทธิ์';
    } finally {
      content.inert = false;
    }
  }

  async function load() {
    const request = ++revision;
    if (!date.value) return;
    try {
      const data = await rpc('get_pr_schedule',{p_day:date.value});
      if (request !== revision || !detail.isConnected) return;
      render(data);
      feedback.textContent = '';
    } catch (error) {
      if (request !== revision || !detail.isConnected) return;
      if (error.code === 'PGRST202') {
        detail.remove();
        return;
      }
      feedback.textContent = 'โหลดตารางจองพนักงานไม่ได้';
    }
  }

  function render(data) {
    const previousTimeline = content.querySelector('.pr-timeline');
    const previousScroll = previousTimeline?.scrollLeft;
    const openRounds = new Set([...content.querySelectorAll('[data-round-id][open]')].map(editor => editor.dataset.roundId));
    const liveUpdates = [];
    updateLiveBars = () => liveUpdates.forEach(update => update(Date.now()));
    const settingsOpen = content.querySelector('.pr-settings')?.open;
    const openPeople = new Set([...content.querySelectorAll('[data-pr-person][open]')].map(card => card.dataset.prPerson));
    content.replaceChildren();
    const time = value => timeAtShop(timezone,new Date(value));
    const now = Date.now();
    const left = Date.parse(data.start);
    const right = Date.parse(data.end);
    const settings = data.settings;
    const timeline = node('div',null,'pr-timeline');
    const quarter = 15 * 60000;
    const slots = Math.ceil((right-left)/quarter);
    timeline.dataset.day = date.value;
    timeline.style.setProperty('--pr-slot-count',String(slots));
    const header = node('div',null,'pr-time-axis');
    header.append(node('span','พนักงาน PR','pr-axis-label'));
    for (let index = 0; index < slots; index++) {
      const label = time(left+index*quarter);
      header.append(node('span',label,label.endsWith(':00') ? 'pr-hour-tick' : 'pr-quarter-tick'));
    }
    timeline.append(header);
    const legend = node('div',null,'inline-actions');
    const statusColors = data.fixed_rounds
      ? [['กำลังเดินเวลา',settings.auto_color],['กำหนดเวลาแล้ว / จบรอบ',settings.done_color]]
      : [['Auto',settings.auto_color],['ระบุเวลา',settings.timed_color],['จบรอบ',settings.done_color]];
    for (const [label,color] of statusColors) {
      const marker = node('span',label,'pr-legend');
      marker.style.borderInlineStartColor = color;
      legend.append(marker);
    }
    content.append(legend);
    if (!data.group_ready) content.append(node('p',data.person_groups
      ? 'พนักงานที่ยังไม่ได้เลือกกลุ่ม LINE จะไม่มีการส่งเตือนใกล้หมดเวลาหรือก่อนถึงคิวถัดไป'
      : 'เลือกกลุ่ม LINE เพื่อรับข้อความเตือนใกล้หมดเวลาและก่อนถึงคิวถัดไป','sub'));
    const categoryOrder = new Map((catalog.categories || []).map((category,index) => [category.code,index]));
    const catalogResources = new Map((catalog.resources || []).map(resource =>
      [JSON.stringify([resource.category_code,resource.code]),resource]));
    const listings = new Map();
    for (const resource of data.resources) {
      if (!resource.person) continue;
      const item = catalogResources.get(JSON.stringify([resource.category,resource.code]));
      const list = listings.get(resource.person) || [];
      list.push({...resource,position:item?.display?.position || resource.position});
      listings.set(resource.person,list);
    }
    const rank = item => categoryOrder.get(item?.category) ?? Number.MAX_SAFE_INTEGER;
    const firstListing = person => listings.get(person.id)?.[0];
    for (const list of listings.values()) list.sort((a,b) => rank(a)-rank(b));
    const orderedPeople = [...data.people].sort((a,b) =>
      rank(firstListing(a))-rank(firstListing(b)) ||
        (firstListing(a)?.category || '').localeCompare(firstListing(b)?.category || '') ||
        a.name.localeCompare(b.name,'th'));
    const positions = person => [...new Set((listings.get(person.id) || []).map(item => item.position).filter(Boolean))];
    const visibleRounds = data.rounds.filter(round => round.status !== 'cancelled');
    let timelineCategory;
    for (const person of orderedPeople) {
      const rounds = visibleRounds.filter(round => round.person === person.id);
      if (person.retired && !rounds.length) continue;
      const total = rounds.reduce((sum,round) => {
        const start = Date.parse(round.started || round.start);
        return (round.stopped || round.credited) && start >= left && start < right ? sum + creditHours(round) : sum;
      },0);
      const listing = firstListing(person);
      const category = listing?.category || '';
      if (timelineCategory !== category) {
        const divider = node('div',null,'pr-person-row pr-category-row');
        divider.append(node('strong',listing?.label || 'ยังไม่ระบุหมวด','pr-person-label'));
        timeline.append(divider);
        timelineCategory = category;
      }
      const row = node('section',null,'pr-person-row');
      const label = node('div',null,'pr-person-label');
      label.append(node('strong',person.name + (person.retired ? ' · ออกจากงาน' : '')));
      const jobTitles = positions(person);
      if (jobTitles.length) label.append(node('small',jobTitles.join(' · '),'pr-person-position'));
      label.append(node('small','รวม ' + total + ' ชม.'));
      const resources = listings.get(person.id) || [];
      if (!person.retired && resources.length && openBooking) {
        const book = time => openBooking({resources,day:date.value,time,slot:bookingSlot});
        const add = button('+ จอง',() => book());
        add.setAttribute('aria-label','จอง '+person.name);
        label.append(add);
        row.addEventListener('click',event => {
          const track = event.target.closest('.pr-track');
          if (!track || event.target.closest('button')) return;
          const bounds = track.getBoundingClientRect();
          const offset = Math.max(0,Math.min(bounds.width-1,event.clientX-bounds.left));
          const index = Math.floor(offset/bounds.width*slots);
          book(time(left+index*quarter));
        });
        row.classList.add('pr-can-book');
      }
      row.append(label);
      const track = node('div',null,'pr-track');
      for (const round of rounds) {
        const start = Math.max(left,Date.parse(round.started || round.start));
        const end = Math.min(right,Date.parse(round.credited || round.stopped || round.planned || round.end));
        const live = round.mode === 'auto' && !round.stopped && round.started;
        const bar = button(time(round.started || round.start) + ' · ' + (round.location || 'รอระบุห้อง/โต๊ะ'),() => {
          const editor = content.querySelector('[data-round-id="' + round.id + '"]');
          editor.open = true;
          editor.scrollIntoView({block:'nearest'});
        });
        bar.classList.add('pr-time-bar');
        bar.style.marginInlineStart = Math.max(0,(start-left)/(slots*quarter)*100) + '%';
        const updateWidth = instant => {
          const barEnd = live ? Math.min(right,instant) : end;
          bar.style.width = Math.max(0,(barEnd-start)/(slots*quarter)*100) + '%';
        };
        updateWidth(now);
        if (live) liveUpdates.push(updateWidth);
        bar.style.backgroundColor = round.stopped || (data.fixed_rounds && round.mode !== 'auto') ? settings.done_color : round.mode === 'auto'
          ? settings.auto_color : settings.timed_color;
        track.append(bar);
      }
      row.append(track);
      timeline.append(row);
    }
    content.append(timeline);
    if (previousTimeline?.dataset.day === date.value) {
      timeline.scrollLeft = previousScroll;
    } else if (now >= left && now < right) {
      const axis = timeline.querySelector('.pr-axis-label');
      const tick = axis.nextElementSibling;
      timeline.scrollLeft = Math.max(0,Math.floor((now-left)/quarter)*tick.offsetWidth - tick.offsetWidth);
    }
    if (data.groups.length) {
      const report = node('div',null,'inline-actions');
      const target = node('select');
      target.append(new Option('เลือกกลุ่ม LINE',''),...data.groups.map((item,index) =>
        new Option(item.name || 'กลุ่มที่ '+(index+1),item.id)));
      target.required = true;
      report.append(field('ส่งสรุปชั่วโมง PR ของพนักงานในกลุ่ม',target),button('ส่งสรุปชั่วโมงเข้า LINE',() => {
        if (target.reportValidity()) void save('send_pr_hours_report',{
          p_day:date.value,p_group:target.value
        },'เข้าคิวส่งสรุปชั่วโมงของวันทำการที่เลือกแล้ว');
      }));
      content.append(report);
    }
    if (!data.people.length) content.append(node('p','เพิ่มพนักงานจากรายการ PR ของร้านเพื่อเริ่มใช้ตาราง','sub'));
    for (const round of visibleRounds) {
      const person = data.people.find(item => item.id === round.person);
      const editor = node('details',null,'merchant-settings-panel');
      editor.dataset.roundId = round.id;
      editor.open = openRounds.has(round.id);
      editor.append(node('summary',person.name + ' · ' + time(round.started || round.start) + ' · ' +
        (round.location || 'รอระบุห้อง/โต๊ะ')));
      const end = round.credited || round.stopped || (round.mode !== 'auto' && round.planned) || (!round.started && round.end);
      const fixed = data.fixed_rounds && round.mode !== 'auto';
      editor.append(node('p',(round.stopped ? 'จบรอบ' : fixed && round.started ? 'กำหนดเวลาแล้ว' : round.started ? 'กำลังทำงาน' : (statuses[round.status] || round.status)) +
        ' · ' + (end ? 'ถึง ' + time(end) : 'รอแอดมินกดจบ') + ' · ลงจองโดย ' + round.created_by));
      const scheduledStarted = data.live_hours && !round.started && ['confirmed','checked_in'].includes(round.status) &&
        Date.parse(round.start) <= now;
      if (round.stopped || round.credited || round.status==='completed') {
        if (round.stopped || round.credited) editor.append(node('p','รอบนี้ ' + creditHours(round) + ' ชม.'));
        const cancel = button('ยกเลิกรอบที่จบแล้ว',() => askPrCancellation(reason =>
          save('cancel_pr_booking',{p_booking:round.id,p_reason:reason},'ยกเลิกการจองแล้ว'),true));
        cancel.classList.replace('soft','danger');
        editor.append(cancel);
      } else {
        if (round.started && round.live_next &&
          Date.parse(round.live_next) - now <= settings.reminder_minutes*60000) {
          const alert = node('p','คิวถัดไป ' + time(round.live_next) + ' · แอดมินต้องกดจบรอบนี้เอง');
          alert.setAttribute('role','alert');
          editor.append(alert);
        }
        const controls = node('div',null,'inline-actions');
        const action = (name, extra={}) => save('update_pr_round',{p_booking:round.id,p_action:name,...extra});
        if (!fixed && (round.started || scheduledStarted) && data.live_hours) {
          const hours = node('output');
          hours.setAttribute('aria-label','จำนวนชั่วโมงของรอบ');
          const subtract = button('−',() => action('subtract_hour'));
          subtract.setAttribute('aria-label','ลด 1 ชั่วโมง');
          const add = button('+',() => action('add_hour'));
          add.setAttribute('aria-label','เพิ่ม 1 ชั่วโมง');
          const updateHours = instant => {
            const count = Math.max(1,Math.ceil(((Date.parse(round.planned || (scheduledStarted && round.end)) || instant)-Date.parse(round.started || round.start))/3600000));
            hours.textContent = count + ' ชม.';
            subtract.disabled = count === 1;
          };
          updateHours(now);
          if (round.mode === 'auto' && !round.planned) liveUpdates.push(updateHours);
          controls.append(subtract,hours,add,button('จบรอบ',() => action('stop')));
        } else if (!fixed && round.started) {
          const hours = node('select');
          hours.append(...[1,2,3].map(count => new Option(count+' ชั่วโมง',String(count))));
          controls.append(field('ต่อเวลา',hours),button('ต่อเวลา',() => {
            const from = Math.max(Date.now(),round.planned ? Date.parse(round.planned) : 0);
            void action('extend',{p_end:new Date(from+Number(hours.value)*3600000).toISOString()});
          }),button('จบรอบ',() => action('stop')));
        } else if (!data.live_hours && ['confirmed','checked_in'].includes(round.status)) {
          const minutes = control('number',60);
          minutes.min = 1;
          minutes.max = 1440;
          minutes.required = true;
          controls.append(field('ระยะเวลา (นาที)',minutes),
            button('เริ่ม Auto',() => action('auto')),
            button('เริ่มแบบระบุเวลา',() => {
              if (minutes.reportValidity()) {
                void action('timed',{p_end:new Date(Date.now()+Number(minutes.value)*60000).toISOString()});
              }
            }));
        }
        const cancel = button('ยกเลิกการจอง',() => askPrCancellation(reason =>
          save('cancel_pr_booking',{p_booking:round.id,p_reason:reason},'ยกเลิกการจองแล้ว')));
        cancel.classList.replace('soft','danger');
        controls.append(cancel);
        editor.append(controls);
      }
      content.append(editor);
    }
    if (data.owner) renderSettings(data,settingsOpen,openPeople,orderedPeople,firstListing,positions);
  }

  function refresh(day, reveal = false) {
    if (day) date.value = day;
    if (reveal) {
      if (!detail.open) {
        detail.open = true;
        detail.scrollIntoView({block:'start'});
        return;
      }
      detail.scrollIntoView({block:'start'});
    }
    if (detail.open) return load();
  }

  function renderSettings(data,open,openPeople,orderedPeople,firstListing,positions) {
    const settings = data.settings;
    const detail = node('details',null,'merchant-settings-panel');
    detail.classList.add('pr-settings');
    detail.open = Boolean(open);
    detail.append(node('summary','ตั้งค่าพนักงาน PR และการแจ้งเตือน'));
    const form = node('form',null,'fields');
    const minutes = control('number',settings.reminder_minutes);
    minutes.min = 1;
    minutes.max = 1440;
    minutes.required = true;
    const auto = control('color',settings.auto_color);
    const timed = control('color',settings.timed_color);
    const done = control('color',settings.done_color);
    function groupSelect(value) {
      const select = node('select');
      select.append(new Option('ยังไม่ได้เลือกกลุ่ม',''),...data.groups.map((item,index) =>
        new Option(item.name || 'กลุ่มที่ '+(index+1)+' · ผูก '+new Date(item.connected).toLocaleDateString('th-TH',{timeZone:timezone}),item.id)));
      select.value = data.groups.some(item => item.id === value) ? value : '';
      return select;
    }
    const sharedGroup = !data.person_groups ? groupSelect(settings.admin_target_id) : null;
    const submit = button('บันทึกการตั้งค่า');
    submit.type = 'submit';
    form.append(field('เตือนล่วงหน้า (นาที)',minutes),field('สี Auto',auto),field('สีระบุเวลา',timed),
      field('สีจบรอบ',done));
    if (sharedGroup) form.append(field('กลุ่ม LINE สำหรับเตือนใกล้หมดและคิวถัดไป',sharedGroup));
    form.append(submit);
    form.onsubmit = event => {
      event.preventDefault();
      void save('save_pr_settings',{p_minutes:Number(minutes.value),p_auto:auto.value,p_timed:timed.value,p_done:done.value,p_group:sharedGroup?.value || null});
    };
    detail.append(form);
    if (data.person_groups) detail.append(node('p',
      'ข้อความ “มีรายการจองใหม่” จัดการใน แจ้งเตือนผ่าน LINE ของร้าน ส่วนปุ่มหยุดเตือนเข้ากลุ่มด้านล่างใช้กับการเตือนใกล้หมดและคิวถัดไปของแต่ละคน',
      'sub'));
    const activePeople = orderedPeople.filter(item => !item.retired);
    const unlinked = data.resources.filter(resource => !resource.person);
    if (unlinked.length) {
      const resource = node('select');
      resource.append(...unlinked.map((item,index) => new Option(item.label+' · '+item.name,String(index))));
      const mapping = node('div',null,'inline-actions');
      mapping.append(field('รายการจากหมวด PR',resource),
        button('เพิ่มลงในตาราง PR',() => {
          const item = unlinked[Number(resource.value)];
          void save('save_pr_person',{p_person:null,p_name:item.name,p_category:item.category,p_resource:item.code});
        }));
      detail.append(mapping);
    }
    const roster = node('div',null,'pr-roster');
    let rosterCategory;
    for (const person of activePeople) {
      const listing = firstListing(person);
      const category = listing?.category || '';
      if (rosterCategory !== category) {
        roster.append(node('h4',listing?.label || 'ยังไม่ระบุหมวด','pr-roster-heading'));
        rosterCategory = category;
      }
      const card = node('details',null,'pr-person-card');
      card.dataset.prPerson = person.id;
      card.open = openPeople.has(person.id);
      const jobTitles = positions(person);
      const summary = node('summary',null,'pr-person-summary');
      const identity = node('span',null,'pr-person-identity');
      identity.append(node('strong',[person.name,...jobTitles].join(' · ')));
      summary.append(identity,node('span',person.linked ? 'ผูก LINE แล้ว' : 'รอผูก LINE',
        'pr-person-status' + (person.linked ? ' is-linked' : '')));
      card.append(summary);
      const body = node('div',null,'pr-person-body');
      const grid = node('div',null,'pr-person-grid');
      const manual = node('form',null,'pr-person-control');
      const user = control('text','');
      user.maxLength = 33;
      user.placeholder = person.linked ? 'กรอกเมื่อเปลี่ยน User ID' : 'ขึ้นต้นด้วย U';
      user.autocomplete = 'off';
      user.spellcheck = false;
      user.autocapitalize = 'none';
      user.required = true;
      user.pattern = 'U[0-9a-f]{32}';
      const saveUser = button('บันทึก LINE User ID');
      saveUser.type = 'submit';
      const test = button('ส่งข้อความทดสอบ',() => save('send_pr_line_test',{p_person:person.id},
        'เข้าคิวส่งข้อความทดสอบแล้ว กรุณาให้พนักงานตรวจแชต LINE OA ของร้าน'));
      test.disabled = !person.linked;
      user.oninput = () => { test.disabled = !person.linked || Boolean(user.value); };
      user.onchange = () => {
        user.value = user.value.trim();
        user.oninput();
      };
      manual.onsubmit = event => {
        event.preventDefault();
        void save('save_pr_line_user',{p_person:person.id,p_user:user.value},'บันทึก LINE User ID แล้ว');
      };
      const lineActions = node('div',null,'pr-person-actions');
      lineActions.append(saveUser,test);
      manual.append(field('LINE User ID',user),lineActions);
      grid.append(manual);
      if (data.person_groups) {
        const reminders = node('div',null,'pr-person-control');
        const group = groupSelect(person.reminder_target_id);
        const groupActions = node('div',null,'pr-person-actions');
        groupActions.append(button('บันทึกกลุ่มเตือน',() => save('save_pr_person_reminder_group',
          {p_person:person.id,p_group:group.value || null},'บันทึกกลุ่มเตือนแล้ว')));
        if (person.reminder_target_id) {
          groupActions.append(button('หยุดเตือนเข้ากลุ่ม',() => save('save_pr_person_reminder_group',
            {p_person:person.id,p_group:null},'หยุดเตือนเข้ากลุ่มแล้ว')));
        }
        reminders.append(field('กลุ่ม LINE สำหรับเตือน',group),groupActions);
        grid.append(reminders);
      }
      const secondary = node('div',null,'pr-person-actions pr-person-secondary');
      secondary.append(button('สร้างรหัสผูก LINE',() => save('issue_pr_line_code',{p_person:person.id},
        code => 'ให้ ' + person.name + ' ส่งข้อความในแชตส่วนตัว LINE OA ของร้านภายใน 15 นาที: PR ' + code)));
      if (Object.hasOwn(person,'retired')) {
        if (person.has_link) secondary.append(button('ยกเลิกผูก LINE',() => {
          if (confirm('หยุดส่งข้อความ LINE ให้ '+person.name+'?')) {
            void save('remove_pr_person_link',{p_person:person.id},'ยกเลิกผูก LINE แล้ว');
          }
        }));
        const retire = button('นำพนักงานออก',() => {
          if (confirm('ซ่อน '+person.name+' จากหน้าจองและหยุดแจ้งเตือน LINE? ประวัติการจองจะยังอยู่')) {
            void save('remove_pr_person_link',{p_person:person.id,p_retire:true},'นำพนักงานออกแล้ว');
          }
        });
        retire.classList.replace('soft','danger');
        secondary.append(retire);
      }
      const personFeedback = node('p',null,'pr-person-feedback');
      personFeedback.setAttribute('role','status');
      body.append(grid,secondary,personFeedback);
      card.append(body);
      roster.append(card);
    }
    detail.append(roster);
    content.append(detail);
  }

  return {refresh};
}
