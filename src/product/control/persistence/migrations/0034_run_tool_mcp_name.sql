-- `run_tools.name` of a connector's tool is the alias the model calls it by,
-- which holds only a digest of the tool. This column keeps the name the tool
-- has at its MCP server, for people to read. Any other tool, and every record
-- written before this migration, has none: the digest cannot be reversed.
ALTER TABLE run_tools ADD COLUMN mcp_tool_name BLOB;

-- ADD COLUMN cannot carry a CHECK, so the domain is enforced the way
-- migration 18 enforced its own.
CREATE TRIGGER run_tools_mcp_tool_name_insert BEFORE INSERT ON run_tools
WHEN NEW.mcp_tool_name IS NOT NULL AND
    (typeof(NEW.mcp_tool_name)<>'blob' OR length(NEW.mcp_tool_name) NOT BETWEEN 1 AND 256)
BEGIN SELECT RAISE(ABORT, 'invalid MCP tool name'); END;

CREATE TRIGGER run_tools_mcp_tool_name_update BEFORE UPDATE OF mcp_tool_name ON run_tools
WHEN NEW.mcp_tool_name IS NOT NULL AND
    (typeof(NEW.mcp_tool_name)<>'blob' OR length(NEW.mcp_tool_name) NOT BETWEEN 1 AND 256)
BEGIN SELECT RAISE(ABORT, 'invalid MCP tool name'); END;
