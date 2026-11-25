"use strict";
var __createBinding = (this && this.__createBinding) || (Object.create ? (function(o, m, k, k2) {
    if (k2 === undefined) k2 = k;
    var desc = Object.getOwnPropertyDescriptor(m, k);
    if (!desc || ("get" in desc ? !m.__esModule : desc.writable || desc.configurable)) {
      desc = { enumerable: true, get: function() { return m[k]; } };
    }
    Object.defineProperty(o, k2, desc);
}) : (function(o, m, k, k2) {
    if (k2 === undefined) k2 = k;
    o[k2] = m[k];
}));
var __setModuleDefault = (this && this.__setModuleDefault) || (Object.create ? (function(o, v) {
    Object.defineProperty(o, "default", { enumerable: true, value: v });
}) : function(o, v) {
    o["default"] = v;
});
var __importStar = (this && this.__importStar) || (function () {
    var ownKeys = function(o) {
        ownKeys = Object.getOwnPropertyNames || function (o) {
            var ar = [];
            for (var k in o) if (Object.prototype.hasOwnProperty.call(o, k)) ar[ar.length] = k;
            return ar;
        };
        return ownKeys(o);
    };
    return function (mod) {
        if (mod && mod.__esModule) return mod;
        var result = {};
        if (mod != null) for (var k = ownKeys(mod), i = 0; i < k.length; i++) if (k[i] !== "default") __createBinding(result, mod, k[i]);
        __setModuleDefault(result, mod);
        return result;
    };
})();
Object.defineProperty(exports, "__esModule", { value: true });
exports.QueryHistoryProvider = void 0;
exports.registerQueryHistoryView = registerQueryHistoryView;
const vscode = __importStar(require("vscode"));
class QueryHistoryItem extends vscode.TreeItem {
    constructor(entry) {
        super(QueryHistoryItem.buildLabel(entry), vscode.TreeItemCollapsibleState.None);
        this.entry = entry;
        this.description = QueryHistoryItem.buildDescription(entry);
        this.tooltip = QueryHistoryItem.buildTooltip(entry);
        this.contextValue = entry.pinned ? 'historyItemPinned' : 'historyItem';
        this.iconPath = new vscode.ThemeIcon(entry.pinned ? 'pinned' : 'history');
        this.command = {
            command: 'geode.history.run',
            title: 'Run Query',
            arguments: [entry]
        };
    }
    static buildLabel(entry) {
        const line = entry.query.split('\n').find((l) => l.trim().length > 0) ?? entry.query;
        const trimmed = line.trim();
        return trimmed.length > 80 ? `${trimmed.slice(0, 77)}...` : trimmed;
    }
    static buildDescription(entry) {
        const parts = [];
        if (entry.connectionName) {
            parts.push(entry.connectionName);
        }
        parts.push(new Date(entry.timestamp).toLocaleString());
        return parts.join(' · ');
    }
    static buildTooltip(entry) {
        const lines = [
            `Query:`,
            entry.query
        ];
        if (entry.connectionName) {
            lines.push('');
            lines.push(`Connection: ${entry.connectionName}`);
        }
        return lines.join('\n');
    }
}
class QueryHistoryProvider {
    constructor(context) {
        this.context = context;
        this.entries = [];
        this._onDidChangeTreeData = new vscode.EventEmitter();
        this.onDidChangeTreeData = this._onDidChangeTreeData.event;
        this.entries = this.context.globalState.get(QueryHistoryProvider.STORAGE_KEY, []);
    }
    refresh() {
        this._onDidChangeTreeData.fire(undefined);
    }
    getTreeItem(element) {
        return element;
    }
    getChildren() {
        const ordered = [...this.entries].sort((a, b) => {
            if (a.pinned && !b.pinned)
                return -1;
            if (!a.pinned && b.pinned)
                return 1;
            return b.timestamp - a.timestamp;
        });
        return ordered.map((entry) => new QueryHistoryItem(entry));
    }
    addEntry(query, profile) {
        const normalized = query.trim();
        if (!normalized) {
            return;
        }
        const existingIndex = this.entries.findIndex((entry) => entry.query === normalized && entry.connectionId === profile?.id);
        if (existingIndex !== -1) {
            const existing = this.entries.splice(existingIndex, 1)[0];
            existing.timestamp = Date.now();
            this.entries.unshift(existing);
        }
        else {
            this.entries.unshift({
                id: this.generateId(),
                query: normalized,
                timestamp: Date.now(),
                connectionId: profile?.id,
                connectionName: profile?.name,
                pinned: false
            });
        }
        const maxEntries = vscode.workspace.getConfiguration('geode')
            .get('history.maxEntries', 200);
        const pinned = this.entries.filter((entry) => entry.pinned);
        const unpinned = this.entries.filter((entry) => !entry.pinned);
        if (unpinned.length > maxEntries) {
            unpinned.length = maxEntries;
            this.entries = [...pinned, ...unpinned];
        }
        this.persist();
        this.refresh();
    }
    pinEntry(entry) {
        const target = this.entries.find((e) => e.id === entry.id);
        if (target) {
            target.pinned = true;
            this.persist();
            this.refresh();
        }
    }
    unpinEntry(entry) {
        const target = this.entries.find((e) => e.id === entry.id);
        if (target) {
            target.pinned = false;
            this.persist();
            this.refresh();
        }
    }
    removeEntry(entry) {
        this.entries = this.entries.filter((e) => e.id !== entry.id);
        this.persist();
        this.refresh();
    }
    clear() {
        this.entries = [];
        this.persist();
        this.refresh();
    }
    persist() {
        void this.context.globalState.update(QueryHistoryProvider.STORAGE_KEY, this.entries);
    }
    generateId() {
        return `query-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
    }
}
exports.QueryHistoryProvider = QueryHistoryProvider;
QueryHistoryProvider.STORAGE_KEY = 'geode.queryHistory';
function registerQueryHistoryView(context, onRun) {
    const provider = new QueryHistoryProvider(context);
    const treeView = vscode.window.createTreeView('geodeQueryHistory', {
        treeDataProvider: provider,
        showCollapseAll: false
    });
    context.subscriptions.push(treeView);
    context.subscriptions.push(vscode.commands.registerCommand('geode.history.run', async (entry) => {
        if (entry?.query) {
            await onRun(entry.query);
        }
    }), vscode.commands.registerCommand('geode.history.copy', async (entry) => {
        if (entry?.query) {
            await vscode.env.clipboard.writeText(entry.query);
            vscode.window.showInformationMessage('Query copied to clipboard');
        }
    }), vscode.commands.registerCommand('geode.history.pin', (entry) => {
        if (entry) {
            provider.pinEntry(entry);
        }
    }), vscode.commands.registerCommand('geode.history.unpin', (entry) => {
        if (entry) {
            provider.unpinEntry(entry);
        }
    }), vscode.commands.registerCommand('geode.history.remove', (entry) => {
        if (entry) {
            provider.removeEntry(entry);
        }
    }), vscode.commands.registerCommand('geode.history.clear', async () => {
        const confirm = await vscode.window.showWarningMessage('Clear all query history?', { modal: true }, 'Clear');
        if (confirm === 'Clear') {
            provider.clear();
        }
    }));
    return provider;
}
//# sourceMappingURL=QueryHistoryProvider.js.map