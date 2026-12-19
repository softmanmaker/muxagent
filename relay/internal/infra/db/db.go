package db

import (
	"log"
	"os"
	"time"

	"gorm.io/driver/postgres"
	"gorm.io/gorm"
	"gorm.io/gorm/logger"
)

// Connect opens a connection to the PostgreSQL database.
func Connect(dsn string) (*gorm.DB, error) {
	db, err := gorm.Open(postgres.Open(dsn), &gorm.Config{
		Logger: logger.New(log.New(os.Stderr, "", log.LstdFlags), logger.Config{
			LogLevel:             logger.Warn,
			SlowThreshold:        200 * time.Millisecond,
			ParameterizedQueries: true,
		}),
		TranslateError: true,
	})
	if err != nil {
		return nil, err
	}
	return db, nil
}
