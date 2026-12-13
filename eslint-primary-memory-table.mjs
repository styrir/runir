const tableFields = new Set(["tableName", "targetTable", "evidenceTable", "memoryTable"]);

function isNamedField(node, computed = false) {
  return node?.type === "Literal" ? tableFields.has(node.value) : !computed && tableFields.has(node?.name);
}

function isTableReference(node) {
  if (node.type === "ChainExpression") return isTableReference(node.expression);
  if (node.type === "MemberExpression") return isNamedField(node.property, node.computed);
  return isNamedField(node);
}

function choosesTable(node) {
  const parent = node.parent;
  switch (parent.type) {
    case "Property":
    case "PropertyDefinition":
      return parent.value === node && isNamedField(parent.key, parent.computed);
    case "VariableDeclarator":
      return parent.init === node && isTableReference(parent.id);
    case "AssignmentPattern":
    case "AssignmentExpression":
      return parent.right === node && (isTableReference(parent.left) || choosesTable(parent));
    case "LogicalExpression":
      return parent.right === node && (parent.operator === "??" || parent.operator === "||")
        && (isTableReference(parent.left) || choosesTable(parent));
    case "ConditionalExpression":
      return parent.test !== node && choosesTable(parent);
    case "TSAsExpression":
    case "TSTypeAssertion":
    case "TSSatisfiesExpression":
    case "TSNonNullExpression":
      return parent.expression === node && choosesTable(parent);
    default:
      return false;
  }
}

// Only explicit table-choice expressions are checked. Types, SQL and legacy
// names do not choose the current evidence table.
export default {
  meta: { messages: { useConstant: "Use PRIMARY_MEMORY_TABLE when choosing the current memory table." } },
  create(context) {
    function check(node) {
      if (choosesTable(node)) context.report({ node, messageId: "useConstant" });
    }

    return {
      'Literal[value="semiote"]': check,
      'TemplateLiteral[expressions.length=0][quasis.0.value.cooked="semiote"]': check,
    };
  },
};
