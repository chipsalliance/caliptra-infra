// Licensed under the Apache-2.0 license

use std::path::PathBuf;

use anyhow::Result;
use clap::Parser;
use git2::Repository;

use caliptra_file_header_fix::{
    contains_valid_header, find_files, fix_file, submodule_paths, REQUIRED_TEXT,
};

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

fn main() -> Result<()> {
    let args = Args::parse();
    let pwd = std::env::current_dir()?;

    let repo = if !args.no_vcs {
        let repo = match Repository::discover(&pwd) {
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
    find_files(&pwd, &mut files, repo.as_ref(), &ignore).unwrap();
    files.sort();
    let mut failed = false;
    for file in files.iter() {
        let valid_header = contains_valid_header(file)?;
        if !args.check && !valid_header {
            fix_file(file).unwrap();
        }
        if args.check && !valid_header {
            let path = file.strip_prefix(&pwd)?;
            println!(
                "File \"{}\" doesn't contain \"{REQUIRED_TEXT}\" in the first 3 lines",
                path.display()
            );
            failed = true;
        }
    }
    if failed {
        std::process::exit(2);
    }
    Ok(())
}
