import Foundation
import SQLite3
import UIKit
import Vision

class DBHelper {
    static let shared = DBHelper()
    
    var db: OpaquePointer?
    let databaseName = "helper.db"
    let lock = NSLock()
    
    private init() {
        db = createDB()
        migrate()
    }
    
    func createDB() -> OpaquePointer? {
        lock.withLock {
            let filePath = try! FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                .appendingPathComponent(databaseName).path
            var db: OpaquePointer? = nil
            if sqlite3_open_v2(filePath, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
                print("Successfully opened connection to database at \(filePath)")
                return db
            } else {
                print("Unable to open database.")
                return nil
            }
        }
    }
    
    func migrate() {
        // Create the version table if it doesn't exist
        execSQL(sql: """
            CREATE TABLE IF NOT EXISTS version (
                version INTEGER
            )
        """)
        
        // Get the version from the version table, defaulting to 0
        var version: Int32 = 0
        let query = "SELECT version FROM version"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            if sqlite3_step(statement) == SQLITE_ROW {
                version = sqlite3_column_int(statement, 0)
            }
        }
        sqlite3_finalize(statement)
        
        print("Database version: \(version)")
        
        // If the version is 0, insert the initial version
        if version == 0 {
            execSQL(sql: "INSERT INTO version (version) VALUES (1)")
            print("Initialized database version to 1")
        }
        
        // Add new migrations for the new tables
        if version < 2 {
            execSQL(sql: """
                CREATE TABLE IF NOT EXISTS users (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL
                )
            """)
            
            execSQL(sql: """
                CREATE TABLE IF NOT EXISTS face_embeddings (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    embedding BLOB NOT NULL,
                    date_created DATETIME DEFAULT CURRENT_TIMESTAMP
                )
            """)
            
            execSQL(sql: """
                CREATE TABLE IF NOT EXISTS user_interactions (
                    user_id INTEGER,
                    embedding_id INTEGER,
                    FOREIGN KEY (user_id) REFERENCES users(id),
                    FOREIGN KEY (embedding_id) REFERENCES face_embeddings(id),
                    PRIMARY KEY (user_id, embedding_id)
                )
            """)
            
            updateVersion(newVersion: 2)
        }
        
        if version < 3 {
            execSQL(sql: """
                ALTER TABLE face_embeddings
                ADD COLUMN filename TEXT
            """)
            
            updateVersion(newVersion: 3)
        }

        if version < 4 {
            execSQL(sql: "DELETE FROM user_interactions")
            execSQL(sql: "DELETE FROM face_embeddings")
            updateVersion(newVersion: 4)
        }

        if !versionTableHasColumn("csv_imported") {
            execSQL(sql: "ALTER TABLE version ADD COLUMN csv_imported INTEGER DEFAULT 0")
        }

        if version < 5 {
            updateVersion(newVersion: 5)
        }

        if isCSVImported() {
            print("CSV already imported, skipping")
        } else {
            _ = importPeopleFromCSV()
        }
    }
    
    private func execSQL(sql: String) {
        lock.withLock {
            if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
                let errmsg = String(cString: sqlite3_errmsg(db)!)
                print("SQL Error: \(errmsg) \(sql)")
            } else {
                print("SQL Success: \(sql)")
            }
        }
    }
    
    private func updateVersion(newVersion: Int32) {
        let updateVersion = "UPDATE version SET version = \(newVersion)"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, updateVersion, -1, &statement, nil) == SQLITE_OK {
            if sqlite3_step(statement) == SQLITE_DONE {
                print("Successfully updated version to \(newVersion)")
            } else {
                print("Unable to update version to \(newVersion)")
            }
        }
        sqlite3_finalize(statement)
        print("Migrated to version: \(newVersion)")
    }

    private func versionTableHasColumn(_ columnName: String) -> Bool {
        let query = "PRAGMA table_info(version)"
        var statement: OpaquePointer?

        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing version table info statement: \(String(cString: sqlite3_errmsg(db)!))")
            return false
        }

        defer { sqlite3_finalize(statement) }

        while sqlite3_step(statement) == SQLITE_ROW {
            if let namePointer = sqlite3_column_text(statement, 1) {
                let name = String(cString: namePointer)
                if name == columnName {
                    return true
                }
            }
        }

        return false
    }

    private func isCSVImported() -> Bool {
        let query = "SELECT csv_imported FROM version LIMIT 1"
        var statement: OpaquePointer?

        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing CSV import flag statement: \(String(cString: sqlite3_errmsg(db)!))")
            return false
        }

        defer { sqlite3_finalize(statement) }

        if sqlite3_step(statement) == SQLITE_ROW {
            return sqlite3_column_int(statement, 0) != 0
        }

        return false
    }

    private func setCSVImported(_ imported: Bool) {
        let value = imported ? 1 : 0
        let update = "UPDATE version SET csv_imported = \(value)"
        var statement: OpaquePointer?

        if sqlite3_prepare_v2(db, update, -1, &statement, nil) == SQLITE_OK {
            if sqlite3_step(statement) == SQLITE_DONE {
                print("CSV import flag set to \(value)")
            } else {
                print("Unable to set CSV import flag to \(value): \(String(cString: sqlite3_errmsg(db)!))")
            }
        } else {
            print("Error preparing CSV import flag update: \(String(cString: sqlite3_errmsg(db)!))")
        }

        sqlite3_finalize(statement)
    }
    
    // New function to store a face embedding
    func storeFaceEmbedding(_ embedding: [Float], filename: String) -> Int64? {
        let sql = "INSERT INTO face_embeddings (embedding, filename) VALUES (?, ?)"
        var statement: OpaquePointer?
        
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing statement: \(String(cString: sqlite3_errmsg(db)!))")
            return nil
        }
        
        let data = embedding.withUnsafeBufferPointer { Data(buffer: $0) }
        sqlite3_bind_blob(statement, 1, (data as NSData).bytes, Int32(data.count), nil)
        sqlite3_bind_text(statement, 2, (filename as NSString).utf8String, -1, nil)
        
        guard sqlite3_step(statement) == SQLITE_DONE else {
            print("Error inserting face embedding: \(String(cString: sqlite3_errmsg(db)!))")
            sqlite3_finalize(statement)
            return nil
        }
        
        let embeddingId = sqlite3_last_insert_rowid(db)
        sqlite3_finalize(statement)
        
        return embeddingId
    }
    
    private func blobToFloatArray(_ blob: Data) -> [Float] {
        let count = blob.count / MemoryLayout<Float>.size
        return blob.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: Float.self).baseAddress else { return [] }
            return Array(UnsafeBufferPointer(start: baseAddress, count: count))
        }
    }

    // New function to add a user
    func addUser(name: String) -> Int64? {
        let sql = "INSERT INTO users (name) VALUES (?)"
        var statement: OpaquePointer?
        
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing statement: \(String(cString: sqlite3_errmsg(db)!))")
            return nil
        }
        
        sqlite3_bind_text(statement, 1, (name as NSString).utf8String, -1, nil)
        
        guard sqlite3_step(statement) == SQLITE_DONE else {
            print("Error inserting user: \(String(cString: sqlite3_errmsg(db)!))")
            sqlite3_finalize(statement)
            return nil
        }
        
        let userId = sqlite3_last_insert_rowid(db)
        sqlite3_finalize(statement)
        return userId
    }
    
    func relateUserToEmbedding(userId: Int64, embeddingId: Int64) -> Bool {
        let sql = "INSERT INTO user_interactions (user_id, embedding_id) VALUES (?, ?)"
        var statement: OpaquePointer?
        
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing statement: \(String(cString: sqlite3_errmsg(db)!))")
            return false
        }
        
        sqlite3_bind_int64(statement, 1, userId)
        sqlite3_bind_int64(statement, 2, embeddingId)
        
        guard sqlite3_step(statement) == SQLITE_DONE else {
            print("Error relating user to embedding: \(String(cString: sqlite3_errmsg(db)!))")
            sqlite3_finalize(statement)
            return false
        }
        
        sqlite3_finalize(statement)
        return true
    }
    // New function to retrieve embeddings for a user
    func getEmbeddingsForUser(userId: Int64) -> [[Float]] {
        let sql = """
            SELECT fe.embedding
            FROM face_embeddings fe
            JOIN user_interactions ui ON fe.id = ui.embedding_id
            WHERE ui.user_id = ?
            ORDER BY fe.date_created DESC
        """
        var statement: OpaquePointer?
        var embeddings: [[Float]] = []
        
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing statement: \(String(cString: sqlite3_errmsg(db)!))")
            return embeddings
        }
        
        sqlite3_bind_int64(statement, 1, userId)
        
        while sqlite3_step(statement) == SQLITE_ROW {
            let blobPointer = sqlite3_column_blob(statement, 0)
            let blobSize = sqlite3_column_bytes(statement, 0)
            
            if let blobPointer = blobPointer {
                let data = Data(bytes: blobPointer, count: Int(blobSize))
                embeddings.append(blobToFloatArray(data))
            }
        }
        
        sqlite3_finalize(statement)
        return embeddings
    }
    func saveFrameAsImage(_ image: UIImage) -> String? {
        let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let fileName = "frame_\(Date().timeIntervalSince1970).jpg"
        let fileURL = documentsDirectory.appendingPathComponent(fileName)
        
        guard let data = image.jpegData(compressionQuality: 0.8) else {
            print("Error converting image to JPEG data")
            return nil
        }
        
        do {
            try data.write(to: fileURL)
            return fileName
        } catch {
            print("Error saving image: \(error)")
            return nil
        }
    }
    
    func getAllFaceEmbeddings() -> [([Float], String)] {
        let sql = "SELECT embedding, filename FROM face_embeddings"
        var statement: OpaquePointer?
        var embeddings: [([Float], String)] = []
        
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing statement: \(String(cString: sqlite3_errmsg(db)!))")
            return embeddings
        }
        
        while sqlite3_step(statement) == SQLITE_ROW {
            let blobPointer = sqlite3_column_blob(statement, 0)
            let blobSize = sqlite3_column_bytes(statement, 0)
            let filename = String(cString: sqlite3_column_text(statement, 1))
            
            if let blobPointer = blobPointer {
                let data = Data(bytes: blobPointer, count: Int(blobSize))
                embeddings.append((blobToFloatArray(data), filename))
            }
        }
        
        sqlite3_finalize(statement)
        return embeddings
    }
    
    func clearDatabase() {
        let tables = ["face_embeddings", "user_interactions", "users"]
        
        for table in tables {
            let deleteSQL = "DELETE FROM \(table)"
            var statement: OpaquePointer?
            
            if sqlite3_prepare_v2(db, deleteSQL, -1, &statement, nil) == SQLITE_OK {
                if sqlite3_step(statement) == SQLITE_DONE {
                    print("Successfully cleared table: \(table)")
                } else {
                    print("Error clearing table \(table): \(String(cString: sqlite3_errmsg(db)!))")
                }
            } else {
                print("Error preparing clear statement for table \(table): \(String(cString: sqlite3_errmsg(db)!))")
            }
            
            sqlite3_finalize(statement)
        }
        
        print("Database cleared")
    }

    func resetAndReimport() {
        clearDatabase()
        deleteGeneratedImages()
        setCSVImported(false)
        print("CSV import flag reset")
        _ = importPeopleFromCSV()
    }

    private func deleteGeneratedImages() {
        let fileManager = FileManager.default

        guard let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            print("Unable to locate Documents directory for generated image cleanup")
            return
        }

        do {
            let fileURLs = try fileManager.contentsOfDirectory(at: documentsDirectory, includingPropertiesForKeys: nil)
            var deletedCount = 0
            for fileURL in fileURLs {
                let fileName = fileURL.lastPathComponent
                let fileExtension = fileURL.pathExtension.lowercased()
                let shouldDeleteFrame = fileName.hasPrefix("frame_") && fileExtension == "jpg"
                let shouldDeleteCrop = fileName.hasPrefix("cropped_") && fileExtension == "png"

                guard shouldDeleteFrame || shouldDeleteCrop else { continue }

                try fileManager.removeItem(at: fileURL)
                deletedCount += 1
                print("Deleted generated image: \(fileName)")
            }
            print("Deleted \(deletedCount) generated frame/cropped image files")
        } catch {
            print("Error deleting generated image files: \(error)")
        }
    }

    func getAllUsers() -> [User] {
        var users: [User] = []
        let query = "SELECT id, name FROM users ORDER BY name ASC"
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                let id = sqlite3_column_int64(statement, 0)
                let name = String(cString: sqlite3_column_text(statement, 1))
                users.append(User(id: id, name: name))
            }
        }
        sqlite3_finalize(statement)
        return users
    }
    
    func updateUserName(userId: Int64, newName: String) {
        let query = "UPDATE users SET name = ? WHERE id = ?"
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (newName as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(statement, 2, userId)
            
            if sqlite3_step(statement) != SQLITE_DONE {
                print("Error updating user name: \(String(cString: sqlite3_errmsg(db)!))")
            }
        }
        sqlite3_finalize(statement)
    }
    
    func unassociateUserFromEmbeddings(userId: Int64) {
        print("Unassociating user from embeddings")
        let query = "DELETE FROM user_interactions WHERE user_id = ?"
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_int64(statement, 1, userId)
            
            if sqlite3_step(statement) != SQLITE_DONE {
                print("Error unassociating user from embeddings: \(String(cString: sqlite3_errmsg(db)!))")
            }
        }
        sqlite3_finalize(statement)
    }

    func associateLastEmbeddingWithUser(userName: String) -> Bool {
        // Get the last face embedding
        let getLastEmbeddingSql = "SELECT id FROM face_embeddings ORDER BY date_created DESC LIMIT 1"
        var statement: OpaquePointer?
        var lastEmbeddingId: Int64?
        
        if sqlite3_prepare_v2(db, getLastEmbeddingSql, -1, &statement, nil) == SQLITE_OK {
            if sqlite3_step(statement) == SQLITE_ROW {
                lastEmbeddingId = sqlite3_column_int64(statement, 0)
            }
        }
        sqlite3_finalize(statement)
        
        guard let embeddingId = lastEmbeddingId else {
            print("No face embeddings found")
            return false
        }
        
        // Add or get the user
        let userId = addUser(name: userName) ?? 0
        
        if userId == 0 {
            print("Failed to add or get user")
            return false
        }
        
        // Associate the user with the embedding
        return relateUserToEmbedding(userId: userId, embeddingId: embeddingId)
    }

    func getUnassociatedEmbeddings() -> [(Int64, [Float], String)] {
        let sql = """
            SELECT id, embedding, filename
            FROM face_embeddings
            WHERE id NOT IN (SELECT embedding_id FROM user_interactions)
        """
        var statement: OpaquePointer?
        var embeddings: [(Int64, [Float], String)] = []
        
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing statement: \(String(cString: sqlite3_errmsg(db)!))")
            return embeddings
        }
        
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = sqlite3_column_int64(statement, 0)
            let blobPointer = sqlite3_column_blob(statement, 1)
            let blobSize = sqlite3_column_bytes(statement, 1)
            let filename = String(cString: sqlite3_column_text(statement, 2))
            
            if let blobPointer = blobPointer {
                let data = Data(bytes: blobPointer, count: Int(blobSize))
                embeddings.append((id, blobToFloatArray(data), filename))
            }
        }
        
        sqlite3_finalize(statement)
        return embeddings
    }
    
    func getAssociatedEmbeddings(for userId: Int64) -> [(Int64, [Float], String)] {
        let sql = """
            SELECT fe.id, fe.embedding, fe.filename
            FROM face_embeddings fe
            JOIN user_interactions ui ON fe.id = ui.embedding_id
            WHERE ui.user_id = ?
        """
        var statement: OpaquePointer?
        var embeddings: [(Int64, [Float], String)] = []
        
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing statement: \(String(cString: sqlite3_errmsg(db)!))")
            return embeddings
        }
        
        sqlite3_bind_int64(statement, 1, userId)
        
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = sqlite3_column_int64(statement, 0)
            let blobPointer = sqlite3_column_blob(statement, 1)
            let blobSize = sqlite3_column_bytes(statement, 1)
            let filename = String(cString: sqlite3_column_text(statement, 2))
            
            if let blobPointer = blobPointer {
                let data = Data(bytes: blobPointer, count: Int(blobSize))
                embeddings.append((id, blobToFloatArray(data), filename))
            }
        }
        
        sqlite3_finalize(statement)
        return embeddings
    }
    
    func unassociateEmbeddingFromUser(embeddingId: Int64, userId: Int64) -> Bool {
        let sql = "DELETE FROM user_interactions WHERE user_id = ? AND embedding_id = ?"
        var statement: OpaquePointer?
        
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("Error preparing statement: \(String(cString: sqlite3_errmsg(db)!))")
            return false
        }
        
        sqlite3_bind_int64(statement, 1, userId)
        sqlite3_bind_int64(statement, 2, embeddingId)
        
        let result = sqlite3_step(statement) == SQLITE_DONE
        sqlite3_finalize(statement)
        return result
    }
    
    func getUsersWithEmbeddingInfo() -> [(User, Int, String?)] {
        var usersInfo: [(User, Int, String?)] = []
        let query = """
            SELECT u.id, u.name, COUNT(ui.embedding_id) as embedding_count
            FROM users u
            LEFT JOIN user_interactions ui ON u.id = ui.user_id
            GROUP BY u.id
            ORDER BY u.name
        """
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                let id = sqlite3_column_int64(statement, 0)
                let name = String(cString: sqlite3_column_text(statement, 1))
                let embeddingCount = Int(sqlite3_column_int(statement, 2))
                
                // Get the average embedding and closest filename for this user
                let closestFilename = getClosestEmbeddingFilename(userId: id)
                
                usersInfo.append((User(id: id, name: name), embeddingCount, closestFilename))
            }
        }
        sqlite3_finalize(statement)
        return usersInfo
    }
    
    private func getClosestEmbeddingFilename(userId: Int64) -> String? {
        let query = """
            SELECT fe.embedding, fe.filename
            FROM face_embeddings fe
            JOIN user_interactions ui ON fe.id = ui.embedding_id
            WHERE ui.user_id = ?
        """
        var statement: OpaquePointer?
        var embeddings: [([Float], String)] = []
        
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_int64(statement, 1, userId)
            
            while sqlite3_step(statement) == SQLITE_ROW {
                let blobPointer = sqlite3_column_blob(statement, 0)
                let blobSize = sqlite3_column_bytes(statement, 0)
                let filename = String(cString: sqlite3_column_text(statement, 1))
                
                if let blobPointer = blobPointer {
                    let data = Data(bytes: blobPointer, count: Int(blobSize))
                    embeddings.append((blobToFloatArray(data), filename))
                }
            }
        }
        sqlite3_finalize(statement)
        
        guard !embeddings.isEmpty else { return nil }
        guard let averageEmbedding = averageEmbeddings(embeddings.map { $0.0 }) else { return nil }
        
        return findClosestEmbedding(target: averageEmbedding, embeddings: embeddings)
    }
    
    func findBestMatchingUser(for targetEmbedding: [Float]) -> (User, Double)? {
        let query = """
            SELECT u.id, u.name, fe.embedding
            FROM users u
            JOIN user_interactions ui ON u.id = ui.user_id
            JOIN face_embeddings fe ON ui.embedding_id = fe.id
        """
        var statement: OpaquePointer?
        var bestMatch: (User, Double)? = nil
        
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                let userId = sqlite3_column_int64(statement, 0)
                let name = String(cString: sqlite3_column_text(statement, 1))
                let blobPointer = sqlite3_column_blob(statement, 2)
                let blobSize = sqlite3_column_bytes(statement, 2)
                
                if let blobPointer = blobPointer {
                    let data = Data(bytes: blobPointer, count: Int(blobSize))
                    let embedding = blobToFloatArray(data)
                    let similarity = calculateCosineSimilarity(embedding1: targetEmbedding, embedding2: embedding)
                    if bestMatch == nil || similarity > bestMatch!.1 {
                        bestMatch = (User(id: userId, name: name), similarity)
                    }
                }
            }
        }
        sqlite3_finalize(statement)
        
        return bestMatch
    }
    
    func getUsersWithAverageEmbeddings() -> [(User, [Float])] {
        var usersEmbeddings: [Int64: [[Float]]] = [:]
        var userNames: [Int64: String] = [:]
        var usersWithAverageEmbeddings: [(User, [Float])] = []
        
        let query = """
            SELECT u.id, u.name, fe.embedding
            FROM users u
            JOIN user_interactions ui ON u.id = ui.user_id
            JOIN face_embeddings fe ON ui.embedding_id = fe.id
        """
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                let userId = sqlite3_column_int64(statement, 0)
                let name = String(cString: sqlite3_column_text(statement, 1))
                let blobPointer = sqlite3_column_blob(statement, 2)
                let blobSize = sqlite3_column_bytes(statement, 2)
                
                if let blobPointer = blobPointer {
                    let data = Data(bytes: blobPointer, count: Int(blobSize))
                    let embedding = blobToFloatArray(data)
                    if usersEmbeddings[userId] == nil {
                        usersEmbeddings[userId] = []
                    }
                    usersEmbeddings[userId]?.append(embedding)
                    userNames[userId] = name
                }
            }
        }
        sqlite3_finalize(statement)
        
        for (userId, embeddings) in usersEmbeddings {
            if let averageEmbedding = averageEmbeddings(embeddings) {
                let user = User(id: userId, name: userNames[userId] ?? "Unknown")
                usersWithAverageEmbeddings.append((user, averageEmbedding))
            }
        }
        
        return usersWithAverageEmbeddings
    }

    @discardableResult
    private func importPeopleFromCSV() -> Int {
        print("Importing people from CSV...")

        let faces = Faces()
        
        guard let csvPath = Bundle.main.path(forResource: "people", ofType: "csv"),
              let csvString = try? String(contentsOfFile: csvPath, encoding: .utf8) else {
            print("Failed to load people.csv")
            return 1
        }
        
        let rows = csvString.components(separatedBy: .newlines)
        
        var failed = 0
        
        lock.withLock {
            sqlite3_exec(db, "BEGIN TRANSACTION", nil, nil, nil)
            
            for row in rows {
                let columns = row.components(separatedBy: ",")
                guard columns.count == 3 else { continue }
                
                let name = columns[0]
                let imageName = columns[2]
                
                // Check if the user already exists
                if let existingUser = getUserByName(name) {
                    print("User \(name) already exists with ID: \(existingUser.id)")
                    continue
                }
                
                guard let image = loadImage(named: imageName) else {
                    print("Failed to load image: \(imageName)")
                    failed += 1
                    continue
                }
                
                guard let biggestFace = Self.biggestFace(in: faces.findFaces(image: image)) else {
                    print("No face found in image: \(imageName)")
                    failed += 1
                    continue
                }
                let faceEmbedding = biggestFace.1
                let faceCroppedImage = cropImage(image, toNormalizedBoundingBox: biggestFace.0) ?? image
                
                if let userId = addUser(name: name) {
                    // Save the cropped face image
                    let croppedFileName = "cropped_\(imageName)"
                    if let croppedFilePath = saveImage(faceCroppedImage, withName: croppedFileName) {
                        if let embeddingId = storeFaceEmbedding(faceEmbedding, filename: croppedFilePath) {
                            if !relateUserToEmbedding(userId: userId, embeddingId: embeddingId) {
                                print("Failed to relate user to embedding: \(name)")
                                failed += 1
                            }
                        } else {
                            failed += 1
                            print("Failed to store face embedding: \(name)")
                        }
                    } else {
                        failed += 1
                        print("Failed to save cropped face image: \(name)")
                    }
                } else {
                    failed += 1
                    print("Failed to add user: \(name)")
                }
            }
            
            sqlite3_exec(db, "COMMIT", nil, nil, nil)
        }

        if failed == 0 {
            setCSVImported(true)
            print("CSV import completed successfully")
        } else {
            print("CSV import completed with \(failed) failures")
        }

        return failed
    }
    
    private func loadImage(named imageName: String) -> UIImage? {
        // Try loading from the main bundle
        if let image = UIImage(named: imageName) {
            return image
        }
        
        // Try loading from the "images" directory
        if let imagePath = Bundle.main.path(forResource: imageName, ofType: nil, inDirectory: "images"),
           let image = UIImage(contentsOfFile: imagePath) {
            return image
        }
        
        // Try loading without specifying the directory
        if let imagePath = Bundle.main.path(forResource: imageName, ofType: nil),
           let image = UIImage(contentsOfFile: imagePath) {
            return image
        }
        
        // If all attempts fail, print debug information
        print("Failed to load image: \(imageName)")
        print("Bundle path: \(Bundle.main.bundlePath)")
        print("Resource path: \(Bundle.main.resourcePath ?? "nil")")
        
        // List contents of the bundle
        if let resourcePath = Bundle.main.resourcePath {
            do {
                let contents = try FileManager.default.contentsOfDirectory(atPath: resourcePath)
                print("Bundle contents:")
                for item in contents {
                    print("  \(item)")
                }
            } catch {
                print("Error listing bundle contents: \(error)")
            }
        }
        
        return nil
    }
    
    private func getUserByName(_ name: String) -> User? {
        let query = "SELECT id, name FROM users WHERE name = ?"
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (name as NSString).utf8String, -1, nil)
            
            if sqlite3_step(statement) == SQLITE_ROW {
                let id = sqlite3_column_int64(statement, 0)
                let name = String(cString: sqlite3_column_text(statement, 1))
                sqlite3_finalize(statement)
                return User(id: id, name: name)
            }
        }
        sqlite3_finalize(statement)
        return nil
    }

    private static func biggestFace(in faces: [(CGRect, [Float])]) -> (CGRect, [Float])? {
        faces.max { lhs, rhs in
            lhs.0.width * lhs.0.height < rhs.0.width * rhs.0.height
        }
    }

    private func cropImage(_ image: UIImage, toNormalizedBoundingBox boundingBox: CGRect) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        var rect = VNImageRectForNormalizedRect(boundingBox, cgImage.width, cgImage.height)
        rect.origin = CGPoint(x: rect.minX, y: CGFloat(cgImage.height) - rect.maxY)
        guard let cropped = cgImage.cropping(to: rect) else { return nil }
        return UIImage(cgImage: cropped)
    }
    
    private func saveImage(_ image: UIImage, withName name: String) -> String? {
        guard let data = image.jpegData(compressionQuality: 0.8) else { return nil }
        let filename = name
        let fileManager = FileManager.default
        do {
            let documentsDirectory = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let fileURL = documentsDirectory.appendingPathComponent(filename)
            try data.write(to: fileURL)
            return filename
        } catch {
            print("Error saving image: \(error)")
            return nil
        }
    }
}
