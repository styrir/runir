import { dirname, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = fileURLToPath(new URL(".", import.meta.url));
const srcRoot = resolve(repoRoot, "src");
const adapterPackage = /^(?:hono|@hono\/[^/]+|surrealdb)(?:\/|$)/;
const adapterPath = /^(?:app|storage)(?:[/\\]|$)/;

// Check explicit specifiers, including type imports and re-exports. Transitive
// dependencies and computed specifiers are outside this rule's scope.
export default {
  meta: { messages: { adapter: "Domain code must not import {{specifier}} directly." } },
  create(context) {
    const importerDir = dirname(context.filename);

    function check(source) {
      const specifier = source?.type === "TemplateLiteral" && source.expressions.length === 0
        ? source.quasis[0].value.cooked
        : source?.value;
      if (typeof specifier !== "string") return;

      const modulePath = resolve(specifier.startsWith(".") ? importerDir : repoRoot, specifier);
      if (adapterPackage.test(specifier) || adapterPath.test(relative(srcRoot, modulePath))) {
        context.report({ node: source, messageId: "adapter", data: { specifier } });
      }
    }

    return {
      "ImportDeclaration, ExportAllDeclaration, ExportNamedDeclaration, ImportExpression, TSImportType"(node) {
        check(node.source);
      },
      TSExternalModuleReference(node) { check(node.expression); },
      "CallExpression[callee.name='require']"(node) { check(node.arguments[0]); },
    };
  },
};
