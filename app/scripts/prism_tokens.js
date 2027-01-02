// The languages that load once they are asked for: what each needs, and what defines it.
// `bundle_prism.py` fills in `laterLanguages` and `languageAliases`, above.
function loadLanguage(name) {
  if (!Object.prototype.hasOwnProperty.call(laterLanguages, name)) return;
  var later = laterLanguages[name];
  delete laterLanguages[name];
  later[0].forEach(loadLanguage);
  later[1]();
}

// A template is marked up around its own parts, which Prism finds in hooks that `tokenize` skips.
function tokenizeTemplate(code, language, grammar) {
  var env = { code: code, grammar: grammar, language: language };
  Prism.hooks.run('before-tokenize', env);
  env.tokens = Prism.tokenize(env.code, env.grammar);
  Prism.hooks.run('after-tokenize', env);
  return env.tokens;
}

// Helper function to flatten Prism tokens into simple objects
function flattenPrismTokens(tokens) {
  var result = [];

  function resolveType(token, parentType) {
    var alias = Array.isArray(token.alias) ? token.alias[0] : token.alias;
    if (parentType === 'inserted' || parentType === 'deleted') {
      if (token.type === 'line' || token.type === 'prefix') {
        return parentType;
      }
    }
    if (alias === 'inserted' || alias === 'deleted') {
      return alias;
    }
    if (token.type === 'inserted-sign' || token.type === 'inserted-arrow') {
      return 'inserted';
    }
    if (token.type === 'deleted-sign' || token.type === 'deleted-arrow') {
      return 'deleted';
    }
    return alias || token.type || parentType || 'plain';
  }

  function flatten(token, parentType) {
    if (typeof token === 'string') {
      if (token.length > 0) {
        result.push({ content: token, type: parentType || 'plain' });
      }
    } else if (Array.isArray(token)) {
      token.forEach(function(t) { flatten(t, parentType); });
    } else if (token && typeof token === 'object') {
      var type = resolveType(token, parentType);
      if (typeof token.content === 'string') {
        if (token.content.length > 0) {
          result.push({ content: token.content, type: type });
        }
      } else if (Array.isArray(token.content)) {
        token.content.forEach(function(t) { flatten(t, type); });
      } else if (token.content && typeof token.content === 'object') {
        flatten(token.content, type);
      }
    }
  }

  tokens.forEach(function(token) { flatten(token, null); });
  return result;
}

// Some patterns take seconds on a line like a long base64 string, and nothing can interrupt them.
var longLine = /.{5000}/;

function tokenizeCode(code, language) {
  try {
    if (longLine.test(code)) return [{ content: code, type: 'plain' }];
    if (Object.prototype.hasOwnProperty.call(languageAliases, language)) language = languageAliases[language];
    loadLanguage(language);
    var grammar = Object.prototype.hasOwnProperty.call(Prism.languages, language) && Prism.languages[language];
    // `Prism.languages` has functions of its own too, such as `extend`.
    if (!grammar || typeof grammar === 'function') {
      return [{ content: code, type: 'plain' }];
    }
    var tokens = templateLanguages[language] ? tokenizeTemplate(code, language, grammar) : Prism.tokenize(code, grammar);
    return flattenPrismTokens(tokens);
  } catch (e) {
    return [{ content: code, type: 'plain' }];
  }
}
