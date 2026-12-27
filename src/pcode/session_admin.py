"""`--delete-session`, `--archive-session` and `--unarchive-session`."""

import argparse
import sys

from pcode.sessions import SessionError, archive_session, delete_session, unarchive_session


def change_saved_session(args: argparse.Namespace) -> None:
    """Do the one asked for, exiting with the reason if it can't be done."""
    try:
        if args.delete_session:
            delete_session(args.delete_session, args.session_dir)
        elif args.archive_session:
            archive_session(args.archive_session, args.session_dir)
        else:
            unarchive_session(args.unarchive_session, args.session_dir)
    except SessionError as error:
        sys.exit(f"pcode: {error}")
