function minutes(time) {
  const [hour, minute] = time.split(':').map(Number);
  return 60 * hour + minute;
}

export function bookingTimeOptions(first = '06:00', last = '05:30') {
  const start = minutes(first);
  const end = minutes(last);
  const span = (end - start + 1440) % 1440;
  return Array.from({ length: span / 30 + 1 }, (_, index) => {
    const slot = (start + index * 30) % 1440;
    const time = String(Math.floor(slot / 60)).padStart(2, '0') + (slot % 60 ? ':30' : ':00');
    return new Option(time, time);
  });
}

export function dateAtShop(timezone, instant = new Date()) {
  const parts = Object.fromEntries(new Intl.DateTimeFormat('en-GB', {
    timeZone: timezone, year: 'numeric', month: '2-digit', day: '2-digit'
  }).formatToParts(instant).map(part => [part.type, part.value]));
  return `${parts.year}-${parts.month}-${parts.day}`;
}

export function timeAtShop(timezone, instant = new Date()) {
  return new Intl.DateTimeFormat('en-GB', {
    timeZone: timezone, hour: '2-digit', minute: '2-digit', hourCycle: 'h23'
  }).format(instant);
}

export function nextBookingDate(date) {
  const next = new Date(date + 'T00:00:00Z');
  next.setUTCDate(next.getUTCDate() + 1);
  return next.toISOString().slice(0,10);
}


export function businessDateAtShop(timezone, instant = new Date()) {
  const date = dateAtShop(timezone, instant);
  if (timeAtShop(timezone, instant) >= '06:00') return date;
  const previous = new Date(date + 'T00:00:00Z');
  previous.setUTCDate(previous.getUTCDate() - 1);
  return previous.toISOString().slice(0,10);
}

export function calendarSlotDate(date, time) {
  return date && time && time < '06:00' ? nextBookingDate(date) : date;
}

export function categoryBookingDate(timezone, instant, category) {
  if (!category?.first_start || !category.last_start) return businessDateAtShop(timezone, instant);
  const date = dateAtShop(timezone, instant);
  if (category.first_start <= category.last_start || timeAtShop(timezone, instant) > category.last_start) return date;
  const previous = new Date(date + 'T00:00:00Z');
  previous.setUTCDate(previous.getUTCDate() - 1);
  return previous.toISOString().slice(0,10);
}

export function categorySlotDate(date, time, category) {
  if (!category?.first_start || !category.last_start) return calendarSlotDate(date, time);
  return date && time && category.last_start < category.first_start && time < category.first_start
    ? nextBookingDate(date) : date;
}
