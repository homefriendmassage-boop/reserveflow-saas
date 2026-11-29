const staffPhoto = /^data:image\/(png|jpeg|webp);base64,[A-Za-z0-9+/]+={0,2}$/;

const maxPhotoBytes = 350 * 1024;
const supportedPhotos = ['image/png','image/jpeg','image/webp'];

async function reduceStaffPhoto(file) {
  if (file.size <= maxPhotoBytes) return file;
  const url = URL.createObjectURL(file);
  try {
    const image = new Image();
    image.src = url;
    await image.decode();
    const canvas = document.createElement('canvas');
    const context = canvas.getContext('2d');
    const longest = Math.max(image.naturalWidth,image.naturalHeight);
    for (const size of [1280,960,640,480,320]) {
      const scale = Math.min(1,size / longest);
      canvas.width = Math.max(1,Math.round(image.naturalWidth * scale));
      canvas.height = Math.max(1,Math.round(image.naturalHeight * scale));
      context.fillStyle = '#ffffff';
      context.fillRect(0,0,canvas.width,canvas.height);
      context.drawImage(image,0,0,canvas.width,canvas.height);
      for (const quality of [0.86,0.7,0.55]) {
        const blob = await new Promise(resolve => canvas.toBlob(resolve,'image/jpeg',quality));
        if (blob && blob.size <= maxPhotoBytes) return blob;
      }
    }
    throw new Error('Image exceeds storage limit');
  } finally {
    URL.revokeObjectURL(url);
  }
}

export function renderListResources(panel, categories, resources, save, archive, deleteArchived) {
  const create = (tag, text = '') => Object.assign(document.createElement(tag), { textContent: text });
  const form = create('form');
  form.className = 'fields merchant-resource-fields';
  function field(label, tag = 'input') {
    const wrapper = create('label');
    wrapper.className = 'field';
    const input = create(tag);
    wrapper.append(create('span', label), input);
    form.append(wrapper);
    return input;
  }
  const category = field('หมวดการจอง', 'select');
  category.dataset.listCategory = '';
  category.replaceChildren(...categories.map(row => new Option(row.name, row.code)));
  const resource = field('รายการที่ต้องการแก้ไข', 'select');
  resource.dataset.listResource = '';
  const name = field('ชื่อพนักงานหรือโซนบัตร');
  name.required = true;
  name.maxLength = 100;
  const position = field('ตำแหน่งพนักงาน');
  position.maxLength = 100;
  const description = field('รายละเอียด', 'textarea');
  description.maxLength = 500;
  const capacity = field('จำนวนบัตรสูงสุดต่อการจอง');
  Object.assign(capacity, { type: 'number', min: 1, max: 10, required: true });
  const file = field('รูปพนักงาน · ย่อรูปใหญ่ให้อัตโนมัติ');
  Object.assign(file, { type: 'file', accept: 'image/png,image/jpeg,image/webp' });
  const preview = create('img');
  preview.className = 'live-staff-photo';
  preview.alt = 'รูปพนักงาน';
  const remove = create('button', 'นำรูปออก');
  remove.className = 'btn soft small';
  remove.type = 'button';
  const submit = create('button', 'บันทึกรายการ');
  submit.className = 'btn primary';
  const status = create('p');
  status.setAttribute('role', 'status');
  const removeEntry = create('button', 'ลบรายการออกจากหน้าจอง');
  removeEntry.className = 'btn danger';
  removeEntry.type = 'button';
  const purge = create('button','ลบถาวร');
  purge.className = 'btn danger hidden';
  purge.type = 'button';
  const info = create('p', 'กดแก้ไขที่การ์ดพนักงาน หรือเลือกรายการจากช่องด้านล่าง');
  info.className = 'sub';
  form.append(preview, remove, submit, removeEntry, purge);
  const savedStaff = create('ul');
  savedStaff.className = 'merchant-saved-staff';
  savedStaff.setAttribute('aria-label', 'พนักงานที่บันทึกแล้ว');
  const archived = create('details');
  archived.className = 'merchant-settings-panel hidden';
  const archivedHeading = create('summary','พนักงานที่ซ่อนจากหน้าจอง');
  const archivedList = create('ul');
  archivedList.className = 'merchant-saved-staff';
  archived.append(archivedHeading,archivedList);
  panel.append(info,savedStaff,archived,form,status);
  let photo = null;
  let fileRead = 0;
  function showPhoto() {
    preview.classList.toggle('hidden', !photo);
    remove.classList.toggle('hidden', !photo);
    if (photo) preview.src = photo;
    else preview.removeAttribute('src');
  }
  function loadResource() {
    fileRead++;
    submit.disabled = false;
    const staff = categories.find(row => row.code === category.value).template === 'staff';
    const row = resources.find(row => row.code === resource.value && row.category_code === category.value);
    const isArchived = row?.display?.archived === true;
    removeEntry.classList.toggle('hidden', !row || isArchived);
    purge.classList.toggle('hidden', !staff || !isArchived || !deleteArchived);
    if (staff && isArchived) archived.open = true;
    name.value = row?.name || '';
    position.value = row?.display?.position || '';
    description.value = row?.description || '';
    capacity.value = Math.min(row?.capacity || 10,10);
    capacity.disabled = staff;
    capacity.parentElement.classList.toggle('hidden', staff);
    position.parentElement.classList.toggle('hidden', !staff);
    file.parentElement.classList.toggle('hidden', !staff);
    file.value = '';
    photo = staff ? row?.display?.photo || null : null;
    showPhoto();
  }
  function staffCard(row) {
    const card = create('li');
    if (staffPhoto.test(row.display?.photo || '')) {
      const portrait = create('img');
      Object.assign(portrait,{className:'live-staff-photo',loading:'lazy',alt:'',src:row.display.photo});
      card.append(portrait);
    }
    const details = create('div');
    details.append(create('strong',row.name));
    if (row.display?.position) details.append(create('p',row.display.position));
    const edit = create('button','แก้ไข');
    edit.className = 'btn soft small';
    edit.type = 'button';
    edit.setAttribute('aria-label','แก้ไข '+row.name+(row.display?.position ? ' '+row.display.position : ''));
    edit.addEventListener('click',() => {
      resource.value = row.code;
      loadResource();
      name.focus();
    });
    card.append(details,edit);
    return card;
  }

  function loadCategory() {
    const staff = categories.find(row => row.code === category.value).template === 'staff';
    const all = resources.filter(row => row.category_code===category.value);
    const active = all.filter(row => row.display?.archived!==true);
    const hidden = staff ? all.filter(row => row.display?.archived===true) : [];
    const option = row => {
      const title = [row.name,row.display?.position].filter(Boolean).join(' · ');
      const duplicate = all.some(other => other.code!==row.code && other.name===row.name &&
        other.display?.position===row.display?.position);
      return new Option(duplicate ? title+' · '+row.code.slice(-6) : title,row.code);
    };
    resource.replaceChildren(new Option('+ เพิ่มรายการใหม่',''),...active.map(option));
    if (hidden.length) {
      const group = document.createElement('optgroup');
      group.label = 'พนักงานที่ซ่อนจากหน้าจอง';
      group.append(...hidden.map(option));
      resource.append(group);
    }
    savedStaff.classList.toggle('hidden',!staff || !active.length);
    savedStaff.replaceChildren(...(staff ? active.map(staffCard) : []));
    archived.classList.toggle('hidden',!hidden.length);
    archived.open = false;
    archivedHeading.textContent = 'พนักงานที่ซ่อนจากหน้าจอง ('+hidden.length+')';
    archivedList.replaceChildren(...hidden.map(staffCard));
    loadResource();
  }
  purge.addEventListener('click',async () => {
    if (!resource.value || !confirm('ลบข้อมูลพนักงานที่ซ่อนรายการนี้ถาวรใช่ไหม?')) return;
    purge.disabled = true;
    try {
      await deleteArchived({p_category_code:category.value,p_code:resource.value});
    } finally {
      purge.disabled = false;
    }
  });
  removeEntry.addEventListener('click', async () => {
    if (!resource.value || !confirm('ลบรายการนี้ออกจากหน้าจอง? ประวัติการจองเดิมจะยังอยู่')) return;
    removeEntry.disabled = true;
    try {
      await archive({ p_category_code: category.value, p_code: resource.value });
    } finally {
      removeEntry.disabled = false;
    }
  });
  category.addEventListener('change', loadCategory);
  resource.addEventListener('change', loadResource);
  remove.addEventListener('click', () => { fileRead++; photo = null; file.value = ''; submit.disabled = false; showPhoto(); });
  file.addEventListener('change', async () => {
    const request = ++fileRead;
    const image = file.files[0];
    if (!image) {
      submit.disabled = false;
      return;
    }
    if (!supportedPhotos.includes(image.type)) {
      status.textContent = 'ใช้ไฟล์รูป JPG, PNG หรือ WebP';
      file.value = '';
      submit.disabled = false;
      return;
    }
    submit.disabled = true;
    status.textContent = image.size > maxPhotoBytes ? 'กำลังย่อรูป…' : '';
    try {
      const reduced = await reduceStaffPhoto(image);
      if (request !== fileRead) return;
      const reader = new FileReader();
      const result = await new Promise((resolve,reject) => {
        reader.onload = () => resolve(reader.result);
        reader.onerror = reject;
        reader.readAsDataURL(reduced);
      });
      if (request !== fileRead) return;
      if (!staffPhoto.test(result)) throw new Error('Unsupported image');
      photo = result;
      status.textContent = reduced === image ? '' : 'ย่อรูปแล้ว · ' + Math.ceil(reduced.size / 1024) + ' KB';
      showPhoto();
    } catch {
      if (request !== fileRead) return;
      status.textContent = 'อ่านหรือย่อรูปไม่ได้ กรุณาลองใช้ไฟล์รูปอื่น';
      file.value = '';
    } finally {
      if (request === fileRead) submit.disabled = false;
    }
  });
  form.addEventListener('submit', async event => {
    event.preventDefault();
    if (!name.value.trim() || submit.disabled) return;
    submit.disabled = true;
    await save({
      p_category_code: category.value, p_code: resource.value || null, p_name: name.value.trim(),
      p_description: description.value.trim(), p_position: position.value.trim(),
      p_photo: photo, p_capacity: capacity.disabled ? null : Number(capacity.value)
    });
    submit.disabled = false;
  });
  loadCategory();
}
