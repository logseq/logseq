const { deps_rich, deps_short } = require("../../test/fixtures/unicode.json");
const enabled = process.env.LOGSEQ_TEST_UNICODE === "1";

module.exports = text => enabled ? deps_rich + text : text;
// Keep encoded directory components below the filesystem limit for worker tests.
module.exports.short = text => enabled ? deps_short + text : text;
