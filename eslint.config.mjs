import js from "@eslint/js";
import globals from "globals";
import tseslint from "typescript-eslint";
import noAdapterImports from "./eslint-domain-imports.mjs";
import usePrimaryTable from "./eslint-primary-memory-table.mjs";

export default tseslint.config(
  {
    ignores: [
      ".agents/**",
      ".claude/**",
      ".styrir/**",
      "coverage/**",
      "dist/**",
      "docs/analysis/**",
      "docs/reference/**",
      "node_modules/**",
      "plugins/runir-pi/test/runir-memory-bundle.mjs",
      "src/__tests__/**",
      "site/**",
      ".beads/**",
      ".git/**",
      ".omx/**",
      ".opencode/**",
      ".pipeline/**",
      "harness/adapters/**/venv/**",
      "harness/adapters/**/chroma_db/**",
    ],
  },
  {
    files: ["**/*.{js,mjs,cjs,ts,tsx}"],
    languageOptions: {
      ecmaVersion: "latest",
      globals: {
        ...globals.node,
      },
    },
  },
  {
    files: ["**/*.{js,mjs}"],
    ...js.configs.recommended,
    languageOptions: {
      ...js.configs.recommended.languageOptions,
      ecmaVersion: "latest",
      globals: {
        ...globals.node,
      },
      sourceType: "module",
    },
  },
  {
    files: ["**/*.cjs"],
    ...js.configs.recommended,
    languageOptions: {
      ...js.configs.recommended.languageOptions,
      ecmaVersion: "latest",
      globals: {
        ...globals.node,
      },
      sourceType: "commonjs",
    },
  },
  ...tseslint.configs.recommended.map((config) => ({
    ...config,
    files: ["**/*.{ts,tsx}"],
  })),
  {
    files: ["**/*.{ts,tsx}"],
    rules: {
      "@typescript-eslint/no-empty-object-type": "off",
      "@typescript-eslint/no-explicit-any": "off",
      "@typescript-eslint/no-unused-vars": [
        "error",
        {
          argsIgnorePattern: "^_",
          varsIgnorePattern: "^_",
        },
      ],
    },
  },
  {
    files: ["src/domain/**/*.{js,mjs,cjs,ts,tsx}"],
    plugins: { domain: { rules: { "no-adapter-imports": noAdapterImports } } },
    rules: { "domain/no-adapter-imports": "error" },
  },
  {
    files: ["src/**/*.{js,mjs,cjs,ts,tsx}"],
    ignores: ["**/__tests__/**", "**/*.{test,spec}.*"],
    plugins: { memory: { rules: { "use-primary-table": usePrimaryTable } } },
    rules: { "memory/use-primary-table": "error" },
  },
);
