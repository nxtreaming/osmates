// Usage: node check.mjs --cli <osmates> [--machine <running machine>] [--output <results.json>]
// The official TypeScript SDK's client against `osmates mcp serve` in each protocol era OSMates serves. The SDK checks
// each result against the specification's schemas and a tool's structured output against its output schema; this file
// adds only what a client needs before it can trust a listing: every tool's schemas compile with the SDK's validator.

import { readFileSync, writeFileSync } from 'node:fs';
import { parseArgs } from 'node:util';
import { Client, ProtocolError } from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import { AjvJsonSchemaValidator } from '@modelcontextprotocol/client/validators/ajv';

const { values } = parseArgs({
  options: { cli: { type: 'string' }, machine: { type: 'string' }, output: { type: 'string' } },
});
if (!values.cli) {
  console.error('usage: node check.mjs --cli <osmates> [--machine <running machine>] [--output <results.json>]');
  process.exit(64);
}

const sdk = JSON.parse(
  readFileSync(new URL('./node_modules/@modelcontextprotocol/client/package.json', import.meta.url), 'utf8'),
);
const eras = [
  { version: '2026-07-28', era: 'modern', negotiation: { mode: { pin: '2026-07-28' } } },
  { version: '2025-11-25', era: 'legacy', negotiation: { mode: 'legacy' } },
];
const results = [];
const skipped = [];

// A check that cannot apply to this machine, with the reason; it is neither a pass nor a failure.
function skip(version, name, reason) {
  skipped.push({ version, check: name, reason });
  console.log(`skip ${version} ${name}: ${reason}`);
}

async function check(version, name, body) {
  const started = performance.now();
  try {
    const detail = (await body()) ?? '';
    results.push({ version, check: name, passed: true, detail, milliseconds: Math.round(performance.now() - started) });
    console.log(`pass ${version} ${name}${detail ? `: ${detail}` : ''}`);
  } catch (error) {
    const code = error instanceof ProtocolError ? ` (${error.code})` : '';
    const detail = `${error?.message ?? error}${code}`;
    results.push({ version, check: name, passed: false, detail });
    console.log(`FAIL ${version} ${name}: ${detail}`);
  }
}

function structured(result, tool) {
  if (result.isError) {
    throw new Error(`${tool} failed: ${JSON.stringify(result.content).slice(0, 300)}`);
  }
  if (result.structuredContent === undefined) {
    throw new Error(`${tool} returned no structured content`);
  }
  return `${result.content.length} content blocks and structured content`;
}

// screen_capture leaves structured content out beside its image, which some clients drop otherwise; its text names
// the frame.
function captured(result) {
  if (result.isError) {
    throw new Error(`screen_capture failed: ${JSON.stringify(result.content).slice(0, 300)}`);
  }
  const image = result.content.find((block) => block.type === 'image' && block.data);
  if (!image) {
    throw new Error(`screen_capture returned no image: ${JSON.stringify(result.content).slice(0, 300)}`);
  }
  const text = result.content
    .filter((block) => block.type === 'text')
    .map((block) => block.text)
    .join(' ');
  if (!text.includes('frame_id')) {
    throw new Error(`screen_capture's text names no frame_id: ${text.slice(0, 300)}`);
  }
  return `an image (${image.mimeType}) and its frame_id`;
}

for (const { version, era, negotiation } of eras) {
  const client = new Client(
    { name: 'osmates-conformance', version: sdk.version },
    { versionNegotiation: negotiation, enforceStrictCapabilities: true },
  );
  const transport = new StdioClientTransport({ command: values.cli, args: ['mcp', 'serve'], stderr: 'inherit' });
  let connected = false;
  await check(version, 'connect', async () => {
    await client.connect(transport);
    connected = true;
    if (client.getProtocolEra() !== era) {
      throw new Error(`the era is ${client.getProtocolEra()}`);
    }
    if (client.getNegotiatedProtocolVersion() !== version) {
      throw new Error(`the version is ${client.getNegotiatedProtocolVersion()}`);
    }
    const server = client.getServerVersion();
    if (!server?.name || !server?.version) {
      throw new Error(`the server names itself ${JSON.stringify(server)}`);
    }
    if (!client.getInstructions()) {
      throw new Error('the server gives no instructions');
    }
    return `${server.name} ${server.version}`;
  });
  if (!connected) {
    continue;
  }
  if (era === 'legacy') {
    await check(version, 'ping', async () => {
      await client.ping();
    });
  }
  let tools = [];
  await check(version, 'tools/list', async () => {
    ({ tools } = await client.listTools());
    if (tools.length === 0) {
      throw new Error('no tools');
    }
    const names = new Set(tools.map((tool) => tool.name));
    if (names.size !== tools.length) {
      throw new Error('two tools share a name');
    }
    return `${tools.length} tools`;
  });
  await check(version, 'tool schemas', async () => {
    const validator = new AjvJsonSchemaValidator();
    const failed = [];
    for (const tool of tools) {
      for (const [kind, schema] of [['input', tool.inputSchema], ['output', tool.outputSchema]]) {
        if (schema === undefined) {
          continue;
        }
        try {
          validator.getValidator(schema);
        } catch (error) {
          failed.push(`${tool.name}'s ${kind} schema: ${error.message}`);
        }
      }
    }
    if (failed.length > 0) {
      throw new Error(failed.join('; '));
    }
    return `${tools.filter((tool) => tool.outputSchema).length} output schemas`;
  });
  if (client.getServerCapabilities()?.resources) {
    await check(version, 'resources/templates/list', async () => {
      const { resourceTemplates } = await client.listResourceTemplates();
      return `${resourceTemplates.length} templates`;
    });
    await check(version, 'resources/list', async () => {
      const { resources } = await client.listResources();
      return `${resources.length} resources`;
    });
  }
  await check(version, 'tools/call vm_list', async () =>
    structured(await client.callTool({ name: 'vm_list', arguments: { include_stopped: true } }), 'vm_list'),
  );
  if (values.machine) {
    const vm = values.machine;
    let display = true;
    await check(version, 'tools/call vm_info', async () => {
      const result = await client.callTool({ name: 'vm_info', arguments: { vm } });
      const detail = structured(result, 'vm_info');
      display = Boolean(result.structuredContent.configuration?.display);
      return detail;
    });
    for (const tool of ['vm_snapshots', 'vm_events', 'screen_capture']) {
      if (tool === 'screen_capture' && !display) {
        skip(version, `tools/call ${tool}`, `${vm} has no display: make the source machine with --display`);
        continue;
      }
      await check(version, `tools/call ${tool}`, async () => {
        const result = await client.callTool({ name: tool, arguments: { vm } });
        return tool === 'screen_capture' ? captured(result) : structured(result, tool);
      });
    }
    await check(version, 'resources/read info', async () => {
      const { contents } = await client.readResource({ uri: `osmates://${vm}/info` });
      if (contents.length === 0) {
        throw new Error('no contents');
      }
      return `${contents.length} contents`;
    });
  }
  await client.close();
}

const failures = results.filter((result) => !result.passed);
if (values.output) {
  writeFileSync(
    values.output,
    `${JSON.stringify(
      { sdk: `${sdk.name}@${sdk.version}`, machine: values.machine ?? null, results, skipped },
      null,
      2,
    )}\n`,
  );
}
const skips = skipped.length > 0 ? `, ${skipped.length} skipped` : '';
console.log(
  `${results.length - failures.length} of ${results.length} checks passed${skips} with ${sdk.name}@${sdk.version}.`,
);
process.exit(failures.length === 0 ? 0 : 1);
