// Compares zoder's JSON Schema validator against QC's SchemaValidator (Ajv + ajv-formats)
// across one shared table of schemas and values.
// Usage: bun tests/diff/schema.ts <diff-probe>
import { join } from 'node:path';
import { qcCheckout } from '../parity/qc.ts';
import { Probe } from './probe.ts';

const qcDir = qcCheckout().dir;
const { SchemaValidator } = await import(
  join(qcDir, 'packages/core/src/utils/schemaValidator.ts')
);

const DRAFT_2020 = 'https://json-schema.org/draft/2020-12/schema';
const DRAFT_07 = 'http://json-schema.org/draft-07/schema#';

type Mode = 'coerce' | 'coerce-on-failure' | 'strict';
type Case =
  | {
      name: string;
      op: 'validate';
      mode?: Mode;
      schema: unknown;
      value: unknown;
      checkCoerced?: boolean;
      checkMessage?: boolean;
    }
  | {
      name: string;
      op: 'validate_strict';
      schema: unknown;
      value: unknown;
      checkMessage?: boolean;
    }
  | {
      name: string;
      op: 'validate_schema';
      schema: unknown;
    };

function makeNestedSchema(depth: number): Record<string, unknown> {
  let s: Record<string, unknown> = { type: 'integer', minimum: 1 };
  for (let i = 0; i < depth; i++) {
    s = { type: 'object', required: ['next'], properties: { next: s }, additionalProperties: false };
  }
  return s;
}

function makeNestedValue(depth: number, leaf: unknown): Record<string, unknown> {
  let v: unknown = leaf;
  for (let i = 0; i < depth; i++) v = { next: v };
  return v as Record<string, unknown>;
}

const largeUniqueArr = Array.from({ length: 1500 }, (_, i) => i);
const largeDupArr = [...largeUniqueArr, 742];
const largeObj: Record<string, number> = {};
for (let i = 0; i < 200; i++) largeObj[`k_${i}`] = i;
const largeStr = 'a'.repeat(50_000);

const treeSchema2020 = {
  $schema: DRAFT_2020,
  $defs: {
    node: {
      type: 'object',
      required: ['id'],
      additionalProperties: false,
      properties: {
        id: { type: 'integer' },
        children: { type: 'array', items: { $ref: '#/$defs/node' } },
      },
    },
  },
  $ref: '#/$defs/node',
};

const listSchema07 = {
  $schema: DRAFT_07,
  definitions: {
    link: {
      type: 'object',
      required: ['v'],
      properties: {
        v: { type: 'string' },
        next: { $ref: '#/definitions/link' },
      },
    },
  },
  $ref: '#/definitions/link',
};

const cases: Case[] = [
  // ---- Basic types, wrong types, coercion, empty inputs ----
  { name: 'empty-obj-valid', op: 'validate', schema: { type: 'object' }, value: {} },
  { name: 'empty-arr-as-obj-fail', op: 'validate', schema: { type: 'object' }, value: [], checkMessage: true },
  { name: 'null-root-validate', op: 'validate', schema: { type: 'object' }, value: null, checkMessage: true },
  { name: 'string-root-validate', op: 'validate', schema: { type: 'string' }, value: 'hi', checkMessage: true },
  { name: 'primitive-root-strict-ok', op: 'validate_strict', schema: { type: 'string', minLength: 2 }, value: 'hi' },
  { name: 'primitive-root-strict-fail', op: 'validate_strict', schema: { type: 'string', minLength: 3 }, value: 'hi', checkMessage: true },
  { name: 'null-root-strict-ok', op: 'validate_strict', schema: { type: 'null' }, value: null },
  { name: 'coerce-scalars', op: 'validate', mode: 'coerce', checkCoerced: true, schema: {
    type: 'object',
    properties: { s: { type: 'string' }, n: { type: 'number' }, i: { type: 'integer' }, b: { type: 'boolean' }, z: { type: 'null' } },
  }, value: { s: 42, n: '3.5', i: '7', b: 'true', z: '' } },
  { name: 'coerce-null-to-scalar', op: 'validate', mode: 'coerce', checkCoerced: true, schema: {
    type: 'object',
    properties: { s: { type: 'string' }, n: { type: 'number' }, b: { type: 'boolean' } },
  }, value: { s: null, n: null, b: null } },
  { name: 'strict-no-coerce', op: 'validate', mode: 'strict', schema: {
    type: 'object', properties: { n: { type: 'integer' } },
  }, value: { n: '7' } },
  { name: 'validate-strict-no-coerce', op: 'validate_strict', schema: {
    type: 'object', properties: { n: { type: 'integer' } },
  }, value: { n: '7' } },
  { name: 'bool-schema-true', op: 'validate_strict', schema: true, value: { anything: [1, 2] } },
  { name: 'bool-schema-false', op: 'validate_strict', schema: false, value: 1, checkMessage: true },

  // ---- Type lists ----
  { name: 'type-list-ok-null', op: 'validate_strict', schema: { type: ['string', 'null'] }, value: null },
  { name: 'type-list-ok-str', op: 'validate_strict', schema: { type: ['string', 'null'] }, value: 'ok' },
  { name: 'type-list-fail', op: 'validate_strict', schema: { type: ['string', 'null'] }, value: 42, checkMessage: true },
  { name: 'type-list-preserve-native-coerce', op: 'validate', mode: 'coerce', checkCoerced: true, schema: {
    type: 'object', properties: { v: { type: ['string', 'number'] } },
  }, value: { v: 123 } },
  { name: 'type-list-coerce-second', op: 'validate', mode: 'coerce', checkCoerced: true, schema: {
    type: 'object', properties: { v: { type: ['array', 'integer'] } },
  }, value: { v: '9' } },

  // ---- enum & const of any type ----
  { name: 'enum-mixed-ok-obj-key-order', op: 'validate_strict', schema: {
    enum: [null, true, 1, 'x', [1, 2], { a: 1, b: 2 }],
  }, value: { b: 2, a: 1 } },
  { name: 'enum-mixed-ok-int-float', op: 'validate_strict', schema: { enum: [1] }, value: 1.0 },
  { name: 'enum-mixed-fail-bool-vs-int', op: 'validate_strict', schema: { enum: [1] }, value: true },
  { name: 'enum-mixed-fail-null-vs-false', op: 'validate_strict', schema: { enum: [false] }, value: null },
  { name: 'const-nested-ok', op: 'validate_strict', schema: { const: { a: [1, { b: true }] } }, value: { a: [1, { b: true }] } },
  { name: 'const-nested-fail', op: 'validate_strict', schema: { const: { a: [1, { b: true }] } }, value: { a: [1, { b: false }] }, checkMessage: true },

  // ---- Combinators: anyOf, oneOf, allOf, not, if/then/else ----
  { name: 'anyOf-ok', op: 'validate_strict', schema: { anyOf: [{ type: 'string' }, { type: 'integer' }] }, value: 5 },
  { name: 'anyOf-fail', op: 'validate_strict', schema: { anyOf: [{ type: 'string' }, { type: 'integer' }] }, value: false },
  { name: 'oneOf-ok', op: 'validate_strict', schema: { oneOf: [{ type: 'number', minimum: 10 }, { type: 'number', maximum: 5 }] }, value: 12 },
  { name: 'oneOf-both-fail', op: 'validate_strict', schema: { oneOf: [{ type: 'number', minimum: 0 }, { type: 'number', maximum: 10 }] }, value: 5, checkMessage: true },
  { name: 'oneOf-none-fail', op: 'validate_strict', schema: { oneOf: [{ type: 'string' }, { type: 'boolean' }] }, value: 5 },
  { name: 'allOf-ok', op: 'validate_strict', schema: { allOf: [{ type: 'object', required: ['a'] }, { type: 'object', required: ['b'] }] }, value: { a: 1, b: 2 } },
  { name: 'allOf-fail', op: 'validate_strict', schema: { allOf: [{ type: 'object', required: ['a'] }, { type: 'object', required: ['b'] }] }, value: { a: 1 } },
  { name: 'not-ok', op: 'validate_strict', schema: { not: { type: 'string' } }, value: 123 },
  { name: 'not-fail', op: 'validate_strict', schema: { not: { type: 'string' } }, value: 'nope', checkMessage: true },
  { name: 'if-then-ok', op: 'validate_strict', schema: {
    type: 'object', if: { properties: { kind: { const: 'a' } }, required: ['kind'] }, then: { required: ['x'] }, else: { required: ['y'] },
  }, value: { kind: 'a', x: 1 } },
  { name: 'if-then-fail', op: 'validate_strict', schema: {
    type: 'object', if: { properties: { kind: { const: 'a' } }, required: ['kind'] }, then: { required: ['x'] }, else: { required: ['y'] },
  }, value: { kind: 'a' } },
  { name: 'if-else-ok', op: 'validate_strict', schema: {
    type: 'object', if: { properties: { kind: { const: 'a' } }, required: ['kind'] }, then: { required: ['x'] }, else: { required: ['y'] },
  }, value: { kind: 'b', y: 2 } },
  { name: 'if-else-fail', op: 'validate_strict', schema: {
    type: 'object', if: { properties: { kind: { const: 'a' } }, required: ['kind'] }, then: { required: ['x'] }, else: { required: ['y'] },
  }, value: { kind: 'b' } },
  { name: 'if-without-then-else', op: 'validate_strict', schema: { if: { type: 'string' } }, value: 123 },
  { name: 'coerce-on-failure-union-keep-str', op: 'validate', mode: 'coerce-on-failure', checkCoerced: true, schema: {
    type: 'object', required: ['value'], properties: { value: { oneOf: [{ type: 'string' }, { type: 'number' }] } },
  }, value: { value: '123' } },
  { name: 'coerce-on-failure-commit-on-ok', op: 'validate', mode: 'coerce-on-failure', checkCoerced: true, schema: {
    type: 'object', properties: { offset: { type: 'number' }, enabled: { type: 'boolean' } },
  }, value: { offset: '10', enabled: 'true' } },
  { name: 'coerce-on-failure-no-commit-on-fail', op: 'validate', mode: 'coerce-on-failure', checkCoerced: true, schema: {
    type: 'object', properties: { offset: { type: 'number', minimum: 0 } },
  }, value: { offset: '-1' } },

  // ---- $ref, $defs, definitions, recursion, escaped pointer ----
  { name: 'ref-tree-2020-ok', op: 'validate_strict', schema: treeSchema2020, value: { id: 1, children: [{ id: 2, children: [{ id: 3 }] }, { id: 4 }] } },
  { name: 'ref-tree-2020-fail-deep', op: 'validate_strict', schema: treeSchema2020, value: { id: 1, children: [{ id: 2, children: [{ id: 'bad' }] }] } },
  { name: 'ref-list-07-ok', op: 'validate_strict', schema: listSchema07, value: { v: 'a', next: { v: 'b', next: { v: 'c' } } } },
  { name: 'ref-list-07-fail', op: 'validate_strict', schema: listSchema07, value: { v: 'a', next: { v: 123 } } },
  { name: 'ref-escaped-pointer', op: 'validate_strict', schema: {
    $defs: { 'a/b~c': { type: 'integer', minimum: 5 } },
    $ref: '#/$defs/a~1b~0c',
  }, value: 5 },
  { name: 'ref-2020-siblings-applied', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, $defs: { num: { type: 'number' } }, $ref: '#/$defs/num', minimum: 10,
  }, value: 5 },
  { name: 'ref-07-siblings-applied', op: 'validate_strict', schema: {
    $schema: DRAFT_07, definitions: { num: { type: 'number' } }, $ref: '#/definitions/num', minimum: 10,
  }, value: 5 },
  { name: 'ref-07-siblings-ok', op: 'validate_strict', schema: {
    $schema: DRAFT_07, definitions: { num: { type: 'number' } }, $ref: '#/definitions/num', minimum: 10,
  }, value: 10 },

  // ---- Numeric limits & multipleOf ----
  { name: 'exclusive-min-ok', op: 'validate_strict', schema: { type: 'number', exclusiveMinimum: 5 }, value: 5.01 },
  { name: 'exclusive-min-fail', op: 'validate_strict', schema: { type: 'number', exclusiveMinimum: 5 }, value: 5, checkMessage: true },
  { name: 'exclusive-max-ok', op: 'validate_strict', schema: { type: 'number', exclusiveMaximum: 5 }, value: 4.99 },
  { name: 'exclusive-max-fail', op: 'validate_strict', schema: { type: 'number', exclusiveMaximum: 5 }, value: 5, checkMessage: true },
  { name: 'multipleOf-int-ok', op: 'validate_strict', schema: { type: 'integer', multipleOf: 5 }, value: -15 },
  { name: 'multipleOf-int-fail', op: 'validate_strict', schema: { type: 'integer', multipleOf: 5 }, value: 14, checkMessage: true },
  { name: 'multipleOf-half-ok', op: 'validate_strict', schema: { type: 'number', multipleOf: 0.5 }, value: 2.5 },
  { name: 'multipleOf-0.1-ieee754', op: 'validate_strict', schema: { type: 'number', multipleOf: 0.1 }, value: 0.3 },

  // ---- String pattern & Unicode lengths ----
  { name: 'unicode-emoji-len-1-ok', op: 'validate_strict', schema: { type: 'string', minLength: 1, maxLength: 1 }, value: '😀' },
  { name: 'unicode-emoji-len-2-fail', op: 'validate_strict', schema: { type: 'string', minLength: 2 }, value: '😀', checkMessage: true },
  { name: 'unicode-bmp-cjk-ok', op: 'validate_strict', schema: { type: 'string', minLength: 3, maxLength: 3 }, value: '你好吗' },
  { name: 'unicode-combining-len-2', op: 'validate_strict', schema: { type: 'string', minLength: 2, maxLength: 2 }, value: 'e\u0301' },
  { name: 'unicode-zwj-family-len-7', op: 'validate_strict', schema: { type: 'string', minLength: 7, maxLength: 7 }, value: '👨‍👩‍👧‍👦' },
  { name: 'empty-string-minLength', op: 'validate_strict', schema: { type: 'string', minLength: 1 }, value: '' },
  { name: 'pattern-unicode-prop-ok', op: 'validate_strict', schema: { type: 'string', pattern: '^\\p{L}+$' }, value: 'café你好' },
  { name: 'pattern-unicode-prop-fail', op: 'validate_strict', schema: { type: 'string', pattern: '^\\p{L}+$' }, value: 'abc123' },
  { name: 'pattern-lookahead-ok', op: 'validate_strict', schema: { type: 'string', pattern: '^(?=.*\\d)[a-z\\d]{4,}$' }, value: 'abc1' },
  { name: 'pattern-lookahead-fail', op: 'validate_strict', schema: { type: 'string', pattern: '^(?=.*\\d)[a-z\\d]{4,}$' }, value: 'abcd' },
  { name: 'pattern-ascii-digit-only', op: 'validate_strict', schema: { type: 'string', pattern: '^\\d+$' }, value: '٠١٢' },

  // ---- Arrays: lengths, uniqueItems, prefixItems, tuple items, contains ----
  { name: 'arr-min-max-ok', op: 'validate_strict', schema: { type: 'array', minItems: 2, maxItems: 3 }, value: [1, 2] },
  { name: 'arr-min-fail', op: 'validate_strict', schema: { type: 'array', minItems: 2 }, value: [1], checkMessage: true },
  { name: 'arr-max-fail', op: 'validate_strict', schema: { type: 'array', maxItems: 2 }, value: [1, 2, 3], checkMessage: true },
  { name: 'uniqueItems-objects-dup', op: 'validate_strict', schema: { type: 'array', uniqueItems: true }, value: [{ a: 1, b: 2 }, { b: 2, a: 1 }] },
  { name: 'uniqueItems-int-float-dup', op: 'validate_strict', schema: { type: 'array', uniqueItems: true }, value: [1, 1.0] },
  { name: 'uniqueItems-int-bool-distinct', op: 'validate_strict', schema: { type: 'array', uniqueItems: true }, value: [1, true, 0, false, null] },
  { name: 'prefixItems-2020-ok', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, type: 'array', prefixItems: [{ type: 'string' }, { type: 'integer' }], items: false,
  }, value: ['a', 1] },
  { name: 'prefixItems-2020-extra-fail', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, type: 'array', prefixItems: [{ type: 'string' }, { type: 'integer' }], items: false,
  }, value: ['a', 1, 2] },
  { name: 'prefixItems-2020-items-schema-ok', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, type: 'array', prefixItems: [{ type: 'string' }], items: { type: 'integer' },
  }, value: ['a', 1, 2, 3] },
  { name: 'prefixItems-2020-items-schema-fail', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, type: 'array', prefixItems: [{ type: 'string' }], items: { type: 'integer' },
  }, value: ['a', 1, 'bad'] },
  { name: 'tuple-07-ok', op: 'validate_strict', schema: {
    $schema: DRAFT_07, type: 'array', items: [{ type: 'string' }, { type: 'integer' }], additionalItems: false,
  }, value: ['a', 1] },
  { name: 'tuple-07-extra-fail', op: 'validate_strict', schema: {
    $schema: DRAFT_07, type: 'array', items: [{ type: 'string' }, { type: 'integer' }], additionalItems: false,
  }, value: ['a', 1, 2], checkMessage: true },
  { name: 'contains-2020-min-max-ok', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, type: 'array', contains: { type: 'integer' }, minContains: 2, maxContains: 3,
  }, value: ['a', 1, 'b', 2] },
  { name: 'contains-2020-max-fail', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, type: 'array', contains: { type: 'integer' }, minContains: 1, maxContains: 2,
  }, value: [1, 2, 3] },

  // ---- Objects: properties, patternProperties, additionalProperties, counts, dependencies ----
  { name: 'obj-min-max-props-ok', op: 'validate_strict', schema: { type: 'object', minProperties: 1, maxProperties: 2 }, value: { a: 1 } },
  { name: 'obj-min-props-fail', op: 'validate_strict', schema: { type: 'object', minProperties: 1 }, value: {}, checkMessage: true },
  { name: 'obj-max-props-fail', op: 'validate_strict', schema: { type: 'object', maxProperties: 1 }, value: { a: 1, b: 2 }, checkMessage: true },
  { name: 'obj-addProps-false-no-props', op: 'validate_strict', schema: { type: 'object', additionalProperties: false }, value: { a: 1 }, checkMessage: true },
  { name: 'obj-addProps-escaped-path', op: 'validate', schema: {
    type: 'object', properties: { 'a/b~c': { type: 'array', items: { type: 'object', properties: { '0': { type: 'object', additionalProperties: false } } } } },
  }, value: { 'a/b~c': [{ '0': { '-l': 'secret' } }] }, checkMessage: true },
  { name: 'obj-addProps-schema-ok', op: 'validate_strict', schema: {
    type: 'object', properties: { a: { type: 'string' } }, additionalProperties: { type: 'integer' },
  }, value: { a: 'hi', b: 1, c: 2 } },
  { name: 'obj-addProps-schema-fail', op: 'validate_strict', schema: {
    type: 'object', properties: { a: { type: 'string' } }, additionalProperties: { type: 'integer' },
  }, value: { a: 'hi', b: 'bad' } },
  { name: 'obj-patternProps-and-addProps-false-ok', op: 'validate_strict', schema: {
    type: 'object', patternProperties: { '^S_': { type: 'string' }, '^I_': { type: 'integer' } }, additionalProperties: false,
  }, value: { S_name: 'a', I_count: 3 } },
  { name: 'obj-patternProps-and-addProps-false-fail', op: 'validate_strict', schema: {
    type: 'object', patternProperties: { '^S_': { type: 'string' } }, additionalProperties: false,
  }, value: { S_name: 'a', other: 1 }, checkMessage: true },
  { name: 'obj-patternProps-wrong-val', op: 'validate_strict', schema: {
    type: 'object', patternProperties: { '^S_': { type: 'string' } },
  }, value: { S_name: 123 } },
  { name: 'obj-propertyNames-ok', op: 'validate_strict', schema: {
    type: 'object', propertyNames: { pattern: '^[a-z]+$' },
  }, value: { foo: 1, bar: 2 } },
  { name: 'obj-propertyNames-fail', op: 'validate_strict', schema: {
    type: 'object', propertyNames: { pattern: '^[a-z]+$' },
  }, value: { foo: 1, BAR: 2 } },
  { name: 'obj-dependencies-arr-fail', op: 'validate_strict', schema: {
    type: 'object', dependencies: { credit_card: ['billing_address'] },
  }, value: { credit_card: '1234' } },
  { name: 'obj-dependentRequired-2020-fail', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, type: 'object', dependentRequired: { a: ['b'] },
  }, value: { a: 1 } },
  { name: 'obj-dependentSchemas-2020-fail', op: 'validate_strict', schema: {
    $schema: DRAFT_2020, type: 'object', dependentSchemas: { a: { properties: { b: { type: 'integer' } }, required: ['b'] } },
  }, value: { a: 1, b: 'nope' } },

  // ---- Deep nesting and very large inputs ----
  { name: 'deep-nesting-25-ok', op: 'validate_strict', schema: makeNestedSchema(25), value: makeNestedValue(25, 42) },
  { name: 'deep-nesting-25-fail', op: 'validate_strict', schema: makeNestedSchema(25), value: makeNestedValue(25, 0) },
  { name: 'large-unique-array-ok', op: 'validate_strict', schema: { type: 'array', uniqueItems: true, items: { type: 'integer' } }, value: largeUniqueArr },
  { name: 'large-unique-array-dup', op: 'validate_strict', schema: { type: 'array', uniqueItems: true, items: { type: 'integer' } }, value: largeDupArr },
  { name: 'large-object-ok', op: 'validate_strict', schema: { type: 'object', minProperties: 200, maxProperties: 200, additionalProperties: { type: 'integer' } }, value: largeObj },
  { name: 'large-string-ok', op: 'validate_strict', schema: { type: 'string', minLength: 50000, maxLength: 50000 }, value: largeStr },
  { name: 'large-string-fail', op: 'validate_strict', schema: { type: 'string', maxLength: 49999 }, value: largeStr },

  // ---- Formats (all 26 ajv-formats + custom unknown format) ----
  { name: 'fmt-date-leap-ok', op: 'validate_strict', schema: { type: 'string', format: 'date' }, value: '2024-02-29' },
  { name: 'fmt-date-nonleap-fail', op: 'validate_strict', schema: { type: 'string', format: 'date' }, value: '2025-02-29', checkMessage: true },
  { name: 'fmt-time-ok', op: 'validate_strict', schema: { type: 'string', format: 'time' }, value: '23:59:60Z' },
  { name: 'fmt-time-no-tz-fail', op: 'validate_strict', schema: { type: 'string', format: 'time' }, value: '12:34:56' },
  { name: 'fmt-iso-time-ok', op: 'validate_strict', schema: { type: 'string', format: 'iso-time' }, value: '12:34:56.789' },
  { name: 'fmt-date-time-ok', op: 'validate_strict', schema: { type: 'string', format: 'date-time' }, value: '2025-04-08T10:20:30+08:00' },
  { name: 'fmt-date-time-fail', op: 'validate_strict', schema: { type: 'string', format: 'date-time' }, value: '2025-04-08T10:20:30' },
  { name: 'fmt-iso-date-time-ok', op: 'validate_strict', schema: { type: 'string', format: 'iso-date-time' }, value: '2025-04-08 10:20:30' },
  { name: 'fmt-duration-ok', op: 'validate_strict', schema: { type: 'string', format: 'duration' }, value: 'P2W' },
  { name: 'fmt-duration-fail', op: 'validate_strict', schema: { type: 'string', format: 'duration' }, value: 'P1W2D' },
  { name: 'fmt-uri-ok', op: 'validate_strict', schema: { type: 'string', format: 'uri' }, value: 'https://example.com/a?b=1#c' },
  { name: 'fmt-uri-fail', op: 'validate_strict', schema: { type: 'string', format: 'uri' }, value: '/relative/path' },
  { name: 'fmt-uri-ref-ok', op: 'validate_strict', schema: { type: 'string', format: 'uri-reference' }, value: '/relative/path?x=1' },
  { name: 'fmt-uri-template-ok', op: 'validate_strict', schema: { type: 'string', format: 'uri-template' }, value: 'https://example.com/{id}{?q,lang}' },
  { name: 'fmt-uri-template-fail', op: 'validate_strict', schema: { type: 'string', format: 'uri-template' }, value: 'https://example.com/{unclosed' },
  { name: 'fmt-url-ok', op: 'validate_strict', schema: { type: 'string', format: 'url' }, value: 'https://example.com/path' },
  { name: 'fmt-url-loopback-fail', op: 'validate_strict', schema: { type: 'string', format: 'url' }, value: 'http://127.0.0.1/path' },
  { name: 'fmt-email-ok', op: 'validate_strict', schema: { type: 'string', format: 'email' }, value: 'user.name+tag@example.co.uk' },
  { name: 'fmt-email-fail', op: 'validate_strict', schema: { type: 'string', format: 'email' }, value: 'bad@localhost' },
  { name: 'fmt-hostname-ok', op: 'validate_strict', schema: { type: 'string', format: 'hostname' }, value: 'api-1.example.com' },
  { name: 'fmt-hostname-fail', op: 'validate_strict', schema: { type: 'string', format: 'hostname' }, value: '-bad.example.com' },
  { name: 'fmt-ipv4-ok', op: 'validate_strict', schema: { type: 'string', format: 'ipv4' }, value: '192.168.1.1' },
  { name: 'fmt-ipv4-fail', op: 'validate_strict', schema: { type: 'string', format: 'ipv4' }, value: '01.2.3.4' },
  { name: 'fmt-ipv6-ok', op: 'validate_strict', schema: { type: 'string', format: 'ipv6' }, value: '2001:db8::1' },
  { name: 'fmt-ipv6-mapped-ok', op: 'validate_strict', schema: { type: 'string', format: 'ipv6' }, value: '::ffff:192.0.2.128' },
  { name: 'fmt-ipv6-fail', op: 'validate_strict', schema: { type: 'string', format: 'ipv6' }, value: '1::2::3' },
  { name: 'fmt-uuid-ok', op: 'validate_strict', schema: { type: 'string', format: 'uuid' }, value: 'urn:uuid:550e8400-e29b-41d4-a716-446655440000' },
  { name: 'fmt-uuid-fail', op: 'validate_strict', schema: { type: 'string', format: 'uuid' }, value: '550e8400-e29b-41d4-a716-44665544000g' },
  { name: 'fmt-regex-ok', op: 'validate_strict', schema: { type: 'string', format: 'regex' }, value: '^[a-z]+$' },
  { name: 'fmt-regex-fail-z', op: 'validate_strict', schema: { type: 'string', format: 'regex' }, value: 'foo\\Z' },
  { name: 'fmt-regex-fail-syntax', op: 'validate_strict', schema: { type: 'string', format: 'regex' }, value: '[unclosed' },
  { name: 'fmt-json-pointer-ok', op: 'validate_strict', schema: { type: 'string', format: 'json-pointer' }, value: '/a~1b/c~0d' },
  { name: 'fmt-json-pointer-fail', op: 'validate_strict', schema: { type: 'string', format: 'json-pointer' }, value: '/a~2b' },
  { name: 'fmt-json-pointer-frag-ok', op: 'validate_strict', schema: { type: 'string', format: 'json-pointer-uri-fragment' }, value: '#/foo/bar%20baz' },
  { name: 'fmt-rel-json-pointer-ok', op: 'validate_strict', schema: { type: 'string', format: 'relative-json-pointer' }, value: '1/a/b' },
  { name: 'fmt-rel-json-pointer-fail', op: 'validate_strict', schema: { type: 'string', format: 'relative-json-pointer' }, value: '01/a' },
  { name: 'fmt-byte-ok', op: 'validate_strict', schema: { type: 'string', format: 'byte' }, value: 'SGVsbG8=' },
  { name: 'fmt-byte-fail', op: 'validate_strict', schema: { type: 'string', format: 'byte' }, value: 'not-base64!' },
  { name: 'fmt-int32-ok', op: 'validate_strict', schema: { type: 'integer', format: 'int32' }, value: -2147483648 },
  { name: 'fmt-int32-fail', op: 'validate_strict', schema: { type: 'integer', format: 'int32' }, value: 2147483648 },
  { name: 'fmt-int64-ok', op: 'validate_strict', schema: { type: 'number', format: 'int64' }, value: 9007199254740991 },
  { name: 'fmt-int64-fail', op: 'validate_strict', schema: { type: 'number', format: 'int64' }, value: 1.5 },
  { name: 'fmt-float-ok', op: 'validate_strict', schema: { type: 'number', format: 'float' }, value: 3.14 },
  { name: 'fmt-double-ok', op: 'validate_strict', schema: { type: 'number', format: 'double' }, value: 3.14 },
  { name: 'fmt-password-ok', op: 'validate_strict', schema: { type: 'string', format: 'password' }, value: 'anything' },
  { name: 'fmt-binary-ok', op: 'validate_strict', schema: { type: 'string', format: 'binary' }, value: 'anything' },
  { name: 'fmt-custom-unknown-ok', op: 'validate_strict', schema: { type: 'string', format: 'google-duration' }, value: '10s' },

  // ---- Non-standard keywords & future $schema ----
  { name: 'custom-keyword-ignored', op: 'validate', schema: { type: 'object', properties: { e: { type: 'string', enum: ['A', 'B'], 'enum-descriptions': ['a', 'b'] } } }, value: { e: 'B' } },
  { name: 'future-schema-skipped-in-validate', op: 'validate', schema: { $schema: 'https://json-schema.org/draft/2030-99/schema', type: 'object', required: ['x'] }, value: {} },

  // ---- validateSchema (meta-schema validation) ----
  { name: 'meta-valid-obj', op: 'validate_schema', schema: { type: 'object', properties: { a: { type: 'string' } }, required: ['a'] } },
  { name: 'meta-valid-number-root', op: 'validate_schema', schema: { type: 'number' } },
  { name: 'meta-valid-bool-true', op: 'validate_schema', schema: true },
  { name: 'meta-valid-bool-false', op: 'validate_schema', schema: false },
  { name: 'meta-valid-required-outside-props', op: 'validate_schema', schema: { type: 'object', properties: {}, required: ['a'] } },
  { name: 'meta-invalid-type', op: 'validate_schema', schema: { type: 'float' } },
  { name: 'meta-invalid-type-empty', op: 'validate_schema', schema: { type: [] } },
  { name: 'meta-invalid-type-dup', op: 'validate_schema', schema: { type: ['string', 'string'] } },
  { name: 'meta-invalid-minimum', op: 'validate_schema', schema: { minimum: '0' } },
  { name: 'meta-invalid-multipleOf-zero', op: 'validate_schema', schema: { multipleOf: 0 } },
  { name: 'meta-invalid-minLength-neg', op: 'validate_schema', schema: { minLength: -1 } },
  { name: 'meta-invalid-minLength-float', op: 'validate_schema', schema: { minLength: 1.5 } },
  { name: 'meta-invalid-required-dup', op: 'validate_schema', schema: { required: ['a', 'a'] } },
  { name: 'meta-invalid-required-non-str', op: 'validate_schema', schema: { required: [1] } },
  { name: 'meta-invalid-enum-empty-07', op: 'validate_schema', schema: { enum: [] } },
  { name: 'meta-invalid-properties-arr', op: 'validate_schema', schema: { properties: [] } },
  { name: 'meta-invalid-addProps-num', op: 'validate_schema', schema: { additionalProperties: 42 } },
  { name: 'meta-invalid-anyOf-empty', op: 'validate_schema', schema: { anyOf: [] } },
  { name: 'meta-invalid-items-array-2020', op: 'validate_schema', schema: { $schema: DRAFT_2020, items: [{ type: 'string' }] } },
  { name: 'meta-invalid-prefixItems-2020', op: 'validate_schema', schema: { $schema: DRAFT_2020, prefixItems: 'bad' } },
  { name: 'meta-invalid-items-empty-07', op: 'validate_schema', schema: { items: [] } },
  { name: 'meta-valid-unknown-schema', op: 'validate_schema', schema: { $schema: 'https://json-schema.org/draft/2030-99/schema', type: 'bad' } },
  { name: 'unused-broken-ref-in-defs', op: 'validate', schema: { $defs: { unused: { $ref: '#/$defs/missing' } }, type: 'object', required: ['x'] }, value: {} },
  { name: 'coerce-large-scientific-int', op: 'validate', mode: 'coerce', checkCoerced: true, schema: { type: 'object', properties: { n: { type: 'integer' } } }, value: { n: '1e16' } },
];

function runQc(tc: Case): { ok: boolean; error: string | null; value?: unknown } {
  if (tc.op === 'validate_schema') {
    const err = SchemaValidator.validateSchema(tc.schema as any);
    return { ok: err === null, error: err };
  }
  if (tc.op === 'validate_strict') {
    try {
      const err = SchemaValidator.validateStrict(tc.schema as any, structuredClone(tc.value));
      return { ok: err === null, error: err };
    } catch (e) {
      return { ok: false, error: e instanceof Error ? e.message : String(e) };
    }
  }
  const cloned = structuredClone(tc.value);
  const err = SchemaValidator.validate(tc.schema, cloned, tc.mode ?? 'coerce');
  return { ok: err === null, error: err, value: cloned };
}

const probe = new Probe(process.argv[2]);
let failed = 0;
let slowest = 0;

for (const tc of cases) {
  const want = runQc(tc);
  const req: Record<string, unknown> = { schema_op: tc.op, schema: tc.schema };
  if (tc.op !== 'validate_schema') req.value = tc.value;
  if (tc.op === 'validate' && tc.mode) req.mode = tc.mode;
  const got = await probe.ask(req);
  slowest = Math.max(slowest, got.ms ?? 0);

  let mismatch = got.ok !== want.ok;
  let detail = '';
  if (mismatch) {
    detail = `verdict differs: qc=${want.ok} (${JSON.stringify(want.error)}) vs zoder=${got.ok} (${JSON.stringify(got.error)})`;
  } else if (tc.op === 'validate' && tc.checkCoerced) {
    if (!Bun.deepEquals(got.value, want.value, true)) {
      mismatch = true;
      detail = `coerced value differs: qc=${JSON.stringify(want.value)} vs zoder=${JSON.stringify(got.value)}`;
    }
  } else if ('checkMessage' in tc && tc.checkMessage && !want.ok) {
    if (got.error !== want.error) {
      mismatch = true;
      detail = `message differs: qc=${JSON.stringify(want.error)} vs zoder=${JSON.stringify(got.error)}`;
    }
  }

  if (mismatch) {
    failed++;
    console.log(`FAIL ${tc.name}: ${detail}`);
  }
}

probe.close();
console.log(`${cases.length - failed}/${cases.length} schema cases agree with QC; slowest ${slowest} ms`);
process.exit(failed === 0 ? 0 : 1);
