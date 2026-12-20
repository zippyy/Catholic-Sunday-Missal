// Run npm install --no-save --no-package-lock linkedom@0.18.15, then
// node Tests/check_readings.cjs [local-publisher.html].
// Optional local HTML is never committed; output contains metadata only.
const { parseHTML } = require('linkedom');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '../Sources/ReadingsLoader.swift'), 'utf8');
const script = source.match(/extractionScript = #"""\s*([\s\S]*?)\s*"""#/)[1];
function extract(html) {
    const { document } = parseHTML(html);
    return JSON.parse(JSON.stringify(vm.runInNewContext(script, { document })));
}

const headings = ['Reading 1', 'Responsorial Psalm', 'Reading 2', 'Alleluia', 'Gospel'];
const fixture = '<div class="b-lectionary"><h2>Test Sunday</h2></div><div class="b-pager"><div class="current"><time datetime="2026-12-20"></time></div></div>'
    + '<div class="b-verse"><div class="innerblock">'
    + headings.map((title, i) => '<header class="content-header"><h3 class="name">' + title
        + '</h3><p class="address"><a href="#">Reference ' + i + '</a></p></header>'
        + '<p>Example ' + i + '<br>Second line<br><br><strong>Response ' + i + '</strong></p>').join('')
    + '</div></div><footer>Unrelated footer</footer>';
const result = extract(fixture);
assert.equal(result.celebration, 'Test Sunday');
assert.equal(result.date, '2026-12-20');
assert.deepEqual(result.sections.map(x => x.title), headings);
result.sections.forEach((section, i) => {
    assert.equal(section.body, 'Reference ' + i + '\n\nExample ' + i + '\nSecond line\n\nResponse ' + i);
});
assert.deepEqual(extract('<html><header>Checking connection</header></html>').sections, []);
console.log('PASS: five sections, citations, verse breaks, footer exclusion, challenge rejection');
for (const filename of process.argv.slice(2)) {
    const result = extract(fs.readFileSync(filename, 'utf8'));
    for (const kind of ['first', 'second', 'psalm', 'gospel']) {
        assert(result.sections.some(x => x.kind === kind && x.body.length > 30), 'Missing ' + kind);
    }
    console.log('PASS: publisher HTML', result.date, result.sections.map(x => [x.title, x.body.length]));
}
