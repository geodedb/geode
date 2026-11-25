import * as vscode from 'vscode';
import { ConnectionProfile } from '../connections';

interface QueryHistoryEntry {
    id: string;
    query: string;
    timestamp: number;
    connectionId?: string;
    connectionName?: string;
    pinned?: boolean;
}

class QueryHistoryItem extends vscode.TreeItem {
    constructor(public readonly entry: QueryHistoryEntry) {
        super(QueryHistoryItem.buildLabel(entry), vscode.TreeItemCollapsibleState.None);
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

    private static buildLabel(entry: QueryHistoryEntry): string {
        const line = entry.query.split('\n').find((l) => l.trim().length > 0) ?? entry.query;
        const trimmed = line.trim();
        return trimmed.length > 80 ? `${trimmed.slice(0, 77)}...` : trimmed;
    }

    private static buildDescription(entry: QueryHistoryEntry): string {
        const parts: string[] = [];
        if (entry.connectionName) {
            parts.push(entry.connectionName);
        }
        parts.push(new Date(entry.timestamp).toLocaleString());
        return parts.join(' · ');
    }

    private static buildTooltip(entry: QueryHistoryEntry): string {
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

export class QueryHistoryProvider implements vscode.TreeDataProvider<QueryHistoryItem> {
    private static readonly STORAGE_KEY = 'geode.queryHistory';
    private entries: QueryHistoryEntry[] = [];
    private _onDidChangeTreeData = new vscode.EventEmitter<QueryHistoryItem | undefined>();

    readonly onDidChangeTreeData = this._onDidChangeTreeData.event;

    constructor(private readonly context: vscode.ExtensionContext) {
        this.entries = this.context.globalState.get<QueryHistoryEntry[]>(
            QueryHistoryProvider.STORAGE_KEY,
            []
        );
    }

    refresh(): void {
        this._onDidChangeTreeData.fire(undefined);
    }

    getTreeItem(element: QueryHistoryItem): vscode.TreeItem {
        return element;
    }

    getChildren(): vscode.ProviderResult<QueryHistoryItem[]> {
        const ordered = [...this.entries].sort((a, b) => {
            if (a.pinned && !b.pinned) return -1;
            if (!a.pinned && b.pinned) return 1;
            return b.timestamp - a.timestamp;
        });
        return ordered.map((entry) => new QueryHistoryItem(entry));
    }

    addEntry(query: string, profile?: ConnectionProfile): void {
        const normalized = query.trim();
        if (!normalized) {
            return;
        }

        const existingIndex = this.entries.findIndex((entry) =>
            entry.query === normalized && entry.connectionId === profile?.id
        );

        if (existingIndex !== -1) {
            const existing = this.entries.splice(existingIndex, 1)[0];
            existing.timestamp = Date.now();
            this.entries.unshift(existing);
        } else {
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
            .get<number>('history.maxEntries', 200);
        const pinned = this.entries.filter((entry) => entry.pinned);
        const unpinned = this.entries.filter((entry) => !entry.pinned);
        if (unpinned.length > maxEntries) {
            unpinned.length = maxEntries;
            this.entries = [...pinned, ...unpinned];
        }

        this.persist();
        this.refresh();
    }

    pinEntry(entry: QueryHistoryEntry): void {
        const target = this.entries.find((e) => e.id === entry.id);
        if (target) {
            target.pinned = true;
            this.persist();
            this.refresh();
        }
    }

    unpinEntry(entry: QueryHistoryEntry): void {
        const target = this.entries.find((e) => e.id === entry.id);
        if (target) {
            target.pinned = false;
            this.persist();
            this.refresh();
        }
    }

    removeEntry(entry: QueryHistoryEntry): void {
        this.entries = this.entries.filter((e) => e.id !== entry.id);
        this.persist();
        this.refresh();
    }

    clear(): void {
        this.entries = [];
        this.persist();
        this.refresh();
    }

    private persist(): void {
        void this.context.globalState.update(QueryHistoryProvider.STORAGE_KEY, this.entries);
    }

    private generateId(): string {
        return `query-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
    }
}

export function registerQueryHistoryView(
    context: vscode.ExtensionContext,
    onRun: (query: string) => Promise<void>
): QueryHistoryProvider {
    const provider = new QueryHistoryProvider(context);
    const treeView = vscode.window.createTreeView('geodeQueryHistory', {
        treeDataProvider: provider,
        showCollapseAll: false
    });

    context.subscriptions.push(treeView);

    context.subscriptions.push(
        vscode.commands.registerCommand('geode.history.run', async (entry: QueryHistoryEntry) => {
            if (entry?.query) {
                await onRun(entry.query);
            }
        }),
        vscode.commands.registerCommand('geode.history.copy', async (entry: QueryHistoryEntry) => {
            if (entry?.query) {
                await vscode.env.clipboard.writeText(entry.query);
                vscode.window.showInformationMessage('Query copied to clipboard');
            }
        }),
        vscode.commands.registerCommand('geode.history.pin', (entry: QueryHistoryEntry) => {
            if (entry) {
                provider.pinEntry(entry);
            }
        }),
        vscode.commands.registerCommand('geode.history.unpin', (entry: QueryHistoryEntry) => {
            if (entry) {
                provider.unpinEntry(entry);
            }
        }),
        vscode.commands.registerCommand('geode.history.remove', (entry: QueryHistoryEntry) => {
            if (entry) {
                provider.removeEntry(entry);
            }
        }),
        vscode.commands.registerCommand('geode.history.clear', async () => {
            const confirm = await vscode.window.showWarningMessage(
                'Clear all query history?',
                { modal: true },
                'Clear'
            );
            if (confirm === 'Clear') {
                provider.clear();
            }
        })
    );

    return provider;
}
