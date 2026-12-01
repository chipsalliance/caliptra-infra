// Licensed under the Apache-2.0 license

use std::{
    fs::File,
    io::{BufRead, BufReader, Error},
    path::{Path, PathBuf},
};

use anyhow::{anyhow, Result};
use clap::Parser;
use git2::Repository;

const REQUIRED_TEXT: &str = "Licensed under the Apache-2.0 license";
const EXTENSIONS: &[&str] = &[
    "rs", "h", "c", "cpp", "cc", "toml", "sh", "py", "ld", "go", "nix",
];

/// Caliptra tooling to check and apply file headers
#[derive(Parser, Debug)]
#[command(version, about, long_about = None)]
struct Args {
    /// Only check files (don't fix headers)
    #[arg(short, long)]
    check: bool,
    /// Don't use git to ignore files ignored by git
    #[arg(long)]
    no_vcs: bool,
    /// Path to ignore (allowed multiple times)
    #[arg(short, long)]
    ignore: Vec<PathBuf>,
}

fn add_path(path: &Path) -> impl Fn(Error) -> Error + Copy + '_ {
    move |e: Error| Error::new(e.kind(), format!("{path:?}: {e}"))
}

fn check_file_contents(path: &Path, contents: impl BufRead) -> Result<(), Error> {
    const N: usize = 3;
    let wrap_err = add_path(path);

    for line in contents.lines().take(N) {
        if line.map_err(wrap_err)?.contains(REQUIRED_TEXT) {
            return Ok(());
        }
    }
    Err(Error::other(format!(
        "File {path:?} doesn't contain {REQUIRED_TEXT:?} in the first {N} lines"
    )))
}

fn check_file(path: &Path) -> Result<(), Error> {
    let wrap_err = add_path(path);
    check_file_contents(path, BufReader::new(File::open(path).map_err(wrap_err)?))
}

fn fix_file(path: &Path) -> Result<(), Error> {
    let wrap_err = add_path(path);

    let mut contents = Vec::from(match path.extension().and_then(|s| s.to_str()) {
        Some("rs" | "h" | "c" | "cpp" | "cc" | "go") => format!("// {REQUIRED_TEXT}\n"),
        Some("toml" | "sh" | "py" | "nix") => format!("# {REQUIRED_TEXT}\n"),
        Some("ld") => format!("/* {REQUIRED_TEXT} */\n"),
        other => {
            return Err(std::io::Error::other(format!(
                "Unknown extension {other:?}"
            )))
        }
    });
    let mut prev_contents = std::fs::read(path).map_err(wrap_err)?;
    if prev_contents.first() != Some(&b'\n') {
        contents.push(b'\n');
    }
    contents.append(&mut prev_contents);
    std::fs::write(path, contents)?;
    Ok(())
}

/// Return a vector of all submodule paths (absolute)
fn submodule_paths(repo: &Repository) -> Result<Vec<PathBuf>> {
    let work_dir = repo.workdir().ok_or(anyhow!(
        "Could not get git working directory (bare repository?)"
    ))?;
    repo.submodules()?
        .iter()
        .map(|s| Ok(work_dir.join(s.path())))
        .collect()
}

/// Find files to check / fix
///
/// # Arguments:
/// - `dir`: path to start from
/// - `result`: Vec to store paths to selected files
/// - `repo`: Git repository (to ignore paths also ignored by git)
/// - `ignore`: Additional (canonical) paths to ignore
fn find_files(
    dir: &Path,
    result: &mut Vec<PathBuf>,
    repo: Option<&Repository>,
    ignore: &[PathBuf],
) -> Result<()> {
    let wrap_err = add_path(dir);

    for file in std::fs::read_dir(dir).map_err(wrap_err)? {
        let file = file.map_err(wrap_err)?;
        let file_path = &file.path();
        let wrap_err = add_path(file_path);
        let abs_file_path = file_path.canonicalize().map_err(wrap_err)?;
        let file_type = file.file_type().map_err(wrap_err)?;

        if let Some(r) = repo {
            if r.is_path_ignored(&abs_file_path)? {
                continue;
            }
        }

        if ignore.iter().any(|p| p == &abs_file_path) {
            continue;
        }

        if file_type.is_dir() {
            find_files(file_path, result, repo, ignore)?;
        }

        if let Some(Some(extension)) = file.path().extension().map(|s| s.to_str()) {
            if file_type.is_file() && EXTENSIONS.contains(&extension) {
                result.push(file_path.into());
            }
        }
    }
    Ok(())
}

fn main() -> Result<()> {
    let args = Args::parse();
    let pwd = Path::new(".");

    let repo = if !args.no_vcs {
        let repo = match Repository::discover(pwd) {
            Ok(r) => r,
            Err(e) => {
                println!("Failed to discover git repository: {e}");
                std::process::exit(1);
            }
        };
        Some(repo)
    } else {
        None
    };

    let mut ignore = if let Some(r) = &repo {
        submodule_paths(r)?
    } else {
        Vec::new()
    };
    ignore.extend_from_slice(&args.ignore);

    // Filter all elements on our ignore list for those
    // that are actually present and canonicalize the path.
    let ignore: Vec<PathBuf> = ignore
        .iter()
        .filter_map(|p| p.canonicalize().ok())
        .collect();

    let mut files = Vec::new();
    find_files(pwd, &mut files, repo.as_ref(), &ignore).unwrap();
    files.sort();
    let mut failed = false;
    for file in files.iter() {
        if !args.check && check_file(file).is_err() {
            fix_file(file).unwrap();
        }
        if let Err(e) = check_file(file) {
            println!("{e}");
            failed = true;
        }
    }
    if failed {
        std::process::exit(2);
    }
    Ok(())
}

#[cfg(test)]
mod test {
    use crate::*;
    use std::io::ErrorKind;

    #[test]
    fn test_check_success() {
        check_file_contents(
            Path::new("foo/bar.rs"),
            "# Licensed under the Apache-2.0 license".as_bytes(),
        )
        .unwrap();
        check_file_contents(
            Path::new("foo/bar.rs"),
            "/*\n * Licensed under the Apache-2.0 license\n */".as_bytes(),
        )
        .unwrap();
    }

    #[test]
    fn test_check_failures() {
        assert_eq!(
            check_file_contents(Path::new("foo/bar.rs"), "int main()\n {\n // foobar\n".as_bytes()).unwrap_err().to_string(),
             "File \"foo/bar.rs\" doesn't contain \"Licensed under the Apache-2.0 license\" in the first 3 lines");

        assert_eq!(
            check_file_contents(Path::new("bar/foo.sh"), "".as_bytes()).unwrap_err().to_string(),
             "File \"bar/foo.sh\" doesn't contain \"Licensed under the Apache-2.0 license\" in the first 3 lines");

        let err = check_file_contents(Path::new("some/invalid_utf8_file"), [0x80].as_slice())
            .unwrap_err();
        assert_eq!(err.kind(), ErrorKind::InvalidData);
        assert!(err.to_string().contains("some/invalid_utf8_file"));
    }
}
