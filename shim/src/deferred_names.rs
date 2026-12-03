//! Type names printed only when a report of the code generator needs one.
//!
//! In a build the code generator reads a module's types for their layouts and kinds; their names only appear in what
//! it says about a module it fails on or that zjit refuses. Printing the name of every type of every unit was a quarter
//! of what encoding a unit cost, so a build sends no names and keeps the types themselves. The code generator then
//! reports a type by a placeholder with its id, and when its standard error comes back, the shim replaces the
//! placeholders with the names. A dump (the
//! JSON of `ZRUST_KEEP_ZRMIR` or `ZRUST_ZRMIR_ONLY`) is read by people and by `zrust-codegen` on its own, so it keeps
//! the printed names.

use rustc_middle::ty::print::with_no_trimmed_paths;
use rustc_middle::ty;

/// How a placeholder starts: no type rustc prints contains it. The code generator writes placeholders
/// (`TypeLabel` in `src/zrmir.zig`); `docs/ZRMIR.md` §9 has their form.
pub const OPEN: &str = "<<zrust-type ";
/// How a placeholder ends.
pub const CLOSE: &str = ">>";
/// How every line of the code generator's standard error starts that is about one unit, before the unit's `--in`.
pub const REPORT_PREFIX: &str = "zrust-codegen: ";
/// What follows the `--in` of the unit a line is about.
const LABEL_END: char = ':';

/// The name of a type as the code generator reports it, and as a module of a dump has it.
pub fn print(ty: ty::Ty<'_>) -> String {
    with_no_trimmed_paths!(ty.to_string())
}

/// The types of one module, by their ids, whose names its placeholders stand for.
#[derive(Default)]
pub struct Deferred<'tcx> {
    types: Vec<ty::Ty<'tcx>>,
}

impl<'tcx> Deferred<'tcx> {
    /// Takes the type with the next id.
    pub fn push(&mut self, id: u32, ty: ty::Ty<'tcx>) {
        assert_eq!(self.types.len(), id as usize, "types are named in the order of their ids");
        self.types.push(ty);
    }

    pub fn get(&self, id: u32) -> Option<ty::Ty<'tcx>> {
        self.types.get(id as usize).copied()
    }
}

/// `report` with every placeholder replaced by `name(unit, id)`, where `unit` is the position in `labels` of the unit
/// the line is about: the line's own, or the last one named before it, for a message of several lines. A placeholder
/// of no known unit, or one `name` has no name for, stays as it is.
pub fn resolve(report: &str, labels: &[String], mut name: impl FnMut(usize, u32) -> Option<String>) -> String {
    if !report.contains(OPEN) {
        return report.to_string();
    }
    let mut resolved = String::with_capacity(report.len());
    let mut unit = None;
    for line in report.split_inclusive('\n') {
        if let Some(rest) = line.strip_prefix(REPORT_PREFIX) {
            if let Some(found) = unit_of(rest, labels) {
                unit = Some(found);
            }
        }
        let mut rest = line;
        while let Some(start) = rest.find(OPEN) {
            resolved.push_str(&rest[..start]);
            let after = &rest[start + OPEN.len()..];
            let replaced = after.find(CLOSE).and_then(|end| {
                let id = after[..end].parse::<u32>().ok()?;
                Some((name(unit?, id)?, end))
            });
            match replaced {
                Some((text, end)) => {
                    resolved.push_str(&text);
                    rest = &after[end + CLOSE.len()..];
                }
                None => {
                    resolved.push_str(OPEN);
                    rest = after;
                }
            }
        }
        resolved.push_str(rest);
    }
    resolved
}

/// The unit whose `--in` a line starts with (after `REPORT_PREFIX`), the longest one if several do.
fn unit_of(rest: &str, labels: &[String]) -> Option<usize> {
    labels
        .iter()
        .enumerate()
        .filter(|(_, label)| rest.strip_prefix(label.as_str()).is_some_and(|after| after.starts_with(LABEL_END)))
        .max_by_key(|(_, label)| label.len())
        .map(|(index, _)| index)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What the code generator calls the type `id` of a module that does not name it.
    fn placeholder(id: u32) -> String {
        format!("{OPEN}{id}{CLOSE}")
    }

    fn labels() -> Vec<String> {
        vec!["a.cgu-1.zrmir".to_string(), "a.cgu-10.zrmir".to_string()]
    }

    fn names(unit: usize, id: u32) -> Option<String> {
        Some(format!("T{unit}.{id}"))
    }

    #[test]
    fn leaves_a_report_without_placeholders_alone() {
        let report = "zrust-codegen: a.cgu-1.zrmir: zjit\n";
        assert_eq!(resolve(report, &labels(), names), report);
    }

    #[test]
    fn names_each_placeholder_by_the_unit_of_its_line() {
        let report = format!(
            "zrust-codegen: a.cgu-10.zrmir: passing `{}`, which is not a scalar\nzrust-codegen: a.cgu-1.zrmir: `{}` and `{}`\n",
            placeholder(3),
            placeholder(0),
            placeholder(12)
        );
        assert_eq!(
            resolve(&report, &labels(), names),
            "zrust-codegen: a.cgu-10.zrmir: passing `T1.3`, which is not a scalar\nzrust-codegen: a.cgu-1.zrmir: `T0.0` and `T0.12`\n"
        );
    }

    #[test]
    fn names_a_continuation_line_by_the_unit_before_it() {
        let report = format!("zrust-codegen: a.cgu-1.zrmir: refused\n    of `{}`", placeholder(7));
        assert_eq!(resolve(&report, &labels(), names), "zrust-codegen: a.cgu-1.zrmir: refused\n    of `T0.7`");
    }

    #[test]
    fn keeps_what_it_cannot_name() {
        let unknown_unit = format!("zrust-codegen: other.zrmir: `{}`", placeholder(1));
        assert_eq!(resolve(&unknown_unit, &labels(), names), unknown_unit);
        let unknown_id = format!("zrust-codegen: a.cgu-1.zrmir: `{}`", placeholder(9));
        assert_eq!(resolve(&unknown_id, &labels(), |_, id| (id != 9).then(String::new)), unknown_id);
        let unclosed = format!("zrust-codegen: a.cgu-1.zrmir: `{OPEN}4");
        assert_eq!(resolve(&unclosed, &labels(), names), unclosed);
    }
}
