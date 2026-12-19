// A minimal VS Code extension that starts rana lsp over standard input and output
const vscode = require("vscode");
const { LanguageClient } = require("vscode-languageclient/node");

let client;

function activate(context) {
  const rana = vscode.workspace.getConfiguration("ranuncula").get("ranaPath") || "rana";
  const server = { command: rana, args: ["lsp"] };
  client = new LanguageClient(
    "ranuncula",
    "Ranuncula (rana lsp)",
    { run: server, debug: server },
    { documentSelector: [{ scheme: "file", language: "ranuncula" }] },
  );
  context.subscriptions.push(client);
  return client.start();
}

function deactivate() {
  return client ? client.stop() : undefined;
}

module.exports = { activate, deactivate };
