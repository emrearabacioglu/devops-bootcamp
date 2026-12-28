ALTER TABLE team_members ADD COLUMN member_start_date DATE NULL;
ALTER TABLE team_members ADD INDEX idx_member_email (member_emial);

