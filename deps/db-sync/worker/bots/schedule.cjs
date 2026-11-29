const weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const weekdaysChinese = ["日", "一", "二", "三", "四", "五", "六"];

function weeklyIntent(prompt) {
  if (/^(?:帮我|请)?\s*(?:创建|建个|设置|加个|安排)(?:一[个项条])?\s*(?:自动化|定时任务|计划)|^(?:please\s+)?(?:schedule|automate)\b/i.test(prompt)) {
    return true;
  }
  if (/[?？]\s*$/.test(prompt) || /^(?:每周|每星期).(?:的|是|会不会|有没有)/.test(prompt)) return false;
  return /^(?:(?:请|帮我)\s*)?每(?:周|星期)[日一二三四五六天]|^(?:please\s+)?every\s+/i.test(prompt);
}

function weeklyProposal(prompt, timeZone, agent) {
  const chinese = prompt.match(/每(?:周|星期)([日一二三四五六天])/);
  const english = prompt.match(/\b(?:every|on)\s+(sun|mon|tue|wed|thu|fri|sat)(?:day|sday|nesday|rsday|urday)?s?\b/i);
  const weekday = chinese ? weekdaysChinese.indexOf(chinese[1].replace("天", "日"))
    : weekdays.findIndex(day => day.toLowerCase() === english?.[1].toLowerCase());
  if (weekday < 0) return null;
  const date = chinese ?? english;
  const rest = prompt.slice(date.index + date[0].length);
  const time = rest.match(/^\s*(?:at\s+|的\s*)?(?:(上午|下午|晚上)\s*)?([0-2]?\d)(?:(?:[:：]([0-5]\d))|(?:\s*点(?:\s*([0-5]?\d)\s*分?)?))?(?:\s*(am|pm)\b)?/i);
  const hasTime = time && (time[1] || time[3] || time[4] || time[5] || /点/.test(time[0]));
  let hour = hasTime ? Number(time[2]) : 9;
  const period = hasTime ? time[1] ?? time[5]?.toLowerCase() : undefined;
  if (period && hour === 12 && ["上午", "am"].includes(period)) hour = 0;
  if (hour < 12 && ["下午", "晚上", "pm"].includes(period)) hour += 12;
  if (hour > 23 || /^\s*(?:(?:at|的)\s*)?(?:上午|下午|晚上)?\s*\d{1,2}[:：]/.test(rest) && !time?.[3]) return null;
  const task = (hasTime ? rest.slice(time[0].length) : rest).replace(/^[\s,，:：]+/, "").trim();
  return task ? {prompt: task, weekday, hour, minute: Number(time?.[3] ?? time?.[4] ?? 0), timeZone, agent} : null;
}

function nextWeekly(rule, now = Date.now()) {
  const format = new Intl.DateTimeFormat("en-US", {
    timeZone: rule.timeZone, weekday: "short", hour: "2-digit", minute: "2-digit", hourCycle: "h23",
  });
  const weekday = weekdays[rule.weekday];
  const hour = String(rule.hour).padStart(2, "0");
  const minute = String(rule.minute).padStart(2, "0");
  const start = (Math.floor(now / 60000) + 1) * 60000;
  for (let instant = start; instant < start + 8 * 86400000; instant += 60000) {
    const parts = Object.fromEntries(format.formatToParts(instant).map(part => [part.type, part.value]));
    if (parts.weekday === weekday && parts.hour === hour && parts.minute === minute) return new Date(instant);
  }
  throw new Error("No scheduled occurrence was found");
}

module.exports = {weeklyIntent, weeklyProposal, nextWeekly};
