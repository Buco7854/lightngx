// Docusaurus and html-webpack-plugin load this API through CommonJS.
// Delegate to html-minifier, which ships the security fixes as an ES module.
exports.minify = async (html, options) => {
  const { minify } = await import('html-minifier');
  return minify(html, options);
};
