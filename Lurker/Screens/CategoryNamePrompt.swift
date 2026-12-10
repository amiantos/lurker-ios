// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import LurkerKit
import UIKit

/// The name of a custom category (lurker#1531): a new one, or a rename. The web's
/// `CategoryNameModal`.
///
/// The button stays off for a name that is empty, unchanged, or another category's, read
/// against the categories as they stand while it's typed.
enum CategoryNamePrompt {

    enum Purpose {
        /// A new category. With `placing`, that buffer is filed in it in the same step.
        case create(placing: Buffer?)
        case rename(BufferCategory)
    }

    static func present(_ purpose: Purpose, viewModel: ChatViewModel, from host: UIViewController) {
        let renaming: BufferCategory? = if case .rename(let category) = purpose { category } else { nil }
        let placing: Buffer? = if case .create(let buffer) = purpose { buffer } else { nil }
        // What the alert says when the name is free.
        let note = placing.map { "\($0.displayName()) will be moved into it." }
        let alert = UIAlertController(
            title: renaming == nil ? "New Category" : "Rename Category", message: note, preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        let confirm = UIAlertAction(title: renaming == nil ? "Create" : "Rename", style: .default) {
            [weak alert, weak host] _ in
            let name = BufferCategory.normalized(alert?.textFields?.first?.text ?? "")
            guard !name.isEmpty else { return }
            let write: CategoryWrite = renaming.map { .rename(id: $0.id, name: name) }
                ?? .create(name: name, placing: placing?.key)
            guard !viewModel.writeCategory(write), let host else { return }
            ToastView.showNotConnected(over: host.navigationController?.view ?? host.view)
        }
        confirm.isEnabled = false
        alert.addAction(confirm)
        alert.preferredAction = confirm
        alert.addTextField { [weak alert] field in
            field.text = renaming?.name
            field.placeholder = "e.g. Work"
            field.autocapitalizationType = .words
            field.spellCheckingType = .no
            field.returnKeyType = .done
            field.accessibilityLabel = "Category name"
            field.addAction(UIAction { [weak alert, weak field] _ in
                guard let field else { return }
                // Not while an IME is composing: cutting marked text commits half a character.
                // Whole characters come off the end, so an emoji is never cut in two.
                if field.markedTextRange == nil, var text = field.text, !BufferCategory.fits(text) {
                    while !BufferCategory.fits(text) { text.removeLast() }
                    field.text = text
                }
                let name = BufferCategory.normalized(field.text ?? "")
                // Another category's name is taken. This one's own, in another case, is not.
                let other = viewModel.state.category(named: name)
                let taken = other.flatMap { $0.id == renaming?.id ? nil : $0 }
                alert?.message = taken.map { "There is already a category named \($0.name)." } ?? note
                confirm.isEnabled = !name.isEmpty && taken == nil && name != renaming?.name
                    && BufferCategory.fits(name)
            }, for: .editingChanged)
        }
        host.present(alert, animated: true)
    }
}
