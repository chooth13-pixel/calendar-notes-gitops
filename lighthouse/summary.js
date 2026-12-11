// Prints each budgeted number's middle result from the Lighthouse runs next to its limit, so a passing run shows how much room is left; lhci assert prints only the numbers over their limit.
// Use it as: node summary.js <config file>, in the folder lhci collect wrote .lighthouseci/ to.
const fs = require('node:fs');
const path = require('node:path');

const reportFolder = '.lighthouseci';
const [configFile] = process.argv.slice(2);
const assertions = JSON.parse(fs.readFileSync(configFile, 'utf8')).ci.assert.assertions;
const reports = fs
  .readdirSync(reportFolder)
  .filter((name) => name.startsWith('lhr-') && name.endsWith('.json'))
  .map((name) => JSON.parse(fs.readFileSync(path.join(reportFolder, name), 'utf8')));

const middle = (values) => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)];

for (const [audit, [, { maxNumericValue }]] of Object.entries(assertions)) {
  const unit = reports[0].audits[audit].numericUnit;
  const value = middle(reports.map((report) => report.audits[audit].numericValue));
  console.log(`${audit}: ${Math.round(value)} ${unit}, limit ${maxNumericValue} ${unit} (middle of ${reports.length} runs)`);
}
