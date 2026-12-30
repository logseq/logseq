const prefix = process.env.LOGSEQ_TEST_UNICODE === "1"
  ? "é探𠮷한글かなالعربيةעבריתनमस्तेก้q\u0301👩🏽‍💻🏳️‍🌈🇺🇳"
  : "";

module.exports = text => prefix + text;
// Keep encoded directory components below the filesystem limit for worker tests.
module.exports.short = text => prefix ? "探𠮷עברית👩🏽‍💻" + text : text;
