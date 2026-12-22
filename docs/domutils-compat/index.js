// DomUtils 4 no longer re-exports these predicates. Cheerio and css-select
// still use them through the DomUtils 3 API. Use the fixed implementation
// and restore the old exports until those consumers upgrade.
export * from 'domutils-upstream';
export {
  hasChildren,
  isCDATA,
  isComment,
  isDirective,
  isDocument,
  isTag,
  isText,
} from 'domhandler';
