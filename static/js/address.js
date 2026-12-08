// The address of a reference's page (see pages.js)
export const pageAddress = (reference) => "#" + encodeURIComponent(reference);

// The number of the rule whose page the address names, without the "#", or null. A rule's
// page is the rule on the rules page (see rules.js).
export const ruleNumber = (address) => Number((/^\(Rule (\d+)\)$/.exec(address) || [])[1]) || null;
