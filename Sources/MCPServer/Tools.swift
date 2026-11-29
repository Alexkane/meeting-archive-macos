import ArchiveCore

/// The tool definitions `tools/list` returns.
///
/// This is the reference server's `TOOLS` (meeting_archive/mcp_server.py),
/// dumped as JSON and embedded verbatim, key order included. Claude reads
/// these names, descriptions and schemas to decide how to call the server, so
/// "Claude can't tell the two servers apart" (MACOS_APP §6.4) starts here. The
/// conformance suite compares `tools/list` from both servers; regenerate this
/// file from the reference rather than editing it by hand.
enum Tools {
    static let definitions: JSONValue = {
        // Force-try: the text is a compile-time constant checked by the tests.
        try! JSONValue.parse(json)
    }()

    static let names = ["search_meetings", "list_meetings", "get_meeting"]

    private static let json = #"""
[
 {
  "name": "search_meetings",
  "description": "Full-text search across every archived meeting from every note-taker (titles, AI summaries, notes, tasks and full transcripts). Returns matching meetings, best first, with a short excerpt. Plain words are fine; FTS5 syntax (\"exact phrase\", OR, NOT, prefix*) also works.",
  "inputSchema": {
   "type": "object",
   "properties": {
    "query": {
     "type": "string",
     "description": "Words or phrase to search for"
    },
    "limit": {
     "type": "integer",
     "minimum": 1,
     "maximum": 50,
     "default": 10
    }
   },
   "required": [
    "query"
   ]
  }
 },
 {
  "name": "list_meetings",
  "description": "List archived meetings, newest first, optionally filtered by date range and/or an attendee's email address. Use this to browse a period or find every meeting with someone.",
  "inputSchema": {
   "type": "object",
   "properties": {
    "from_date": {
     "type": "string",
     "description": "First day to include, as YYYY-MM-DD in the user's local time zone (e.g. 2026-09-01), or an ISO-8601 timestamp"
    },
    "to_date": {
     "type": "string",
     "description": "Last day to include, as YYYY-MM-DD in the user's local time zone, or an ISO-8601 timestamp"
    },
    "attendee": {
     "type": "string",
     "description": "Email address or part of one"
    },
    "limit": {
     "type": "integer",
     "minimum": 1,
     "maximum": 200,
     "default": 50
    }
   }
  }
 },
 {
  "name": "get_meeting",
  "description": "Get one meeting by id: metadata, attendees, summary, notes, tasks and the transcript. Long transcripts are returned in pages; pass the returned next_offset as transcript_offset to continue.",
  "inputSchema": {
   "type": "object",
   "properties": {
    "id": {
     "type": "string",
     "description": "Meeting id, e.g. 'granola:not_…' or 'jamie:…'"
    },
    "transcript_offset": {
     "type": "integer",
     "minimum": 0,
     "default": 0
    }
   },
   "required": [
    "id"
   ]
  }
 }
]
"""#
}
